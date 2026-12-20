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
    private let avatarSize: CGFloat = 36
    private let avatarSpacing: CGFloat = 10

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

    private var hasTimelineContent: Bool {
        !store.activeMessages.isEmpty
            || !visiblePendingDrafts.isEmpty
            || !visiblePendingSuggestions.isEmpty
            || !visibleAcceptedSuggestions.isEmpty
    }

    var body: some View {
        @Bindable var bindableStore = store
        VStack(spacing: 0) {
            if let notice = store.statusNotice {
                HStack(spacing: 8) {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(AwenTheme.textPrimary)
                    Spacer()
                    Button {
                        store.statusNotice = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                            .foregroundStyle(AwenTheme.textSecondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(AwenTheme.accentSoft)
            }

            if let ch = store.activeChannel, let liveJam = store.activeJamByChannel[ch.id] {
                HStack {
                    Label("\(liveJam.title) is live", systemImage: "waveform")
                        .font(.footnote.bold())
                        .foregroundStyle(AwenTheme.onlineGreen)
                    Spacer()
                    Button("Join Sync") {
                        Task {
                            await store.startOrJoinJam()
                            store.showJamSheet = true
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AwenTheme.onlineGreen)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(AwenTheme.onlineGreen.opacity(0.12))
            }

            ScrollViewReader { proxy in
                ZStack(alignment: .bottom) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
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
                                    .tint(AwenTheme.accent)
                                    .controlSize(.small)
                                    .disabled(store.isLoadingOlderMessages)
                                    Spacer()
                                }
                                .padding(.bottom, 10)
                            } else if let ch = store.activeChannel, hasTimelineContent {
                                ChannelIntroHeaderView(channel: ch)
                            }

                            let messages = store.activeMessages
                            ForEach(Array(messages.enumerated()), id: \.element.id) { idx, msg in
                                let prevMsg = idx > 0 ? messages[idx - 1] : nil
                                let showDate = AwenTimelineHelpers.showDateDivider(for: msg, after: prevMsg)
                                let isPinned = store.isMessagePinned(msg.id, in: msg.channelId)
                                let isGrouped = !showDate && AwenTimelineHelpers.isGroupedContinuation(
                                    msg,
                                    after: prevMsg,
                                    isPinned: isPinned
                                )

                                VStack(alignment: .leading, spacing: 0) {
                                    if showDate {
                                        TimelineDateDividerView(
                                            label: AwenTimelineHelpers.formatDateDivider(msg.createdAt)
                                        )
                                    }
                                    messageRow(msg, isGrouped: isGrouped, precededByDivider: showDate)
                                }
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
                                .padding(.top, 10)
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
                                .padding(.top, 10)
                                .id("suggestion-\(suggestion.id)")
                            }

                            ForEach(visibleAcceptedSuggestions) { notice in
                                AcceptedSuggestionRowView(notice: notice)
                                    .padding(.top, 8)
                                    .id("accepted-suggestion-\(notice.id)")
                            }

                            if hasTimelineContent {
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
                                ChannelEmptyStateView(channel: ch)
                                    .containerRelativeFrame(.vertical, alignment: .bottom) { length, _ in
                                        max(length - 28, 0)
                                    }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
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

                    if !isNearBottom && hasTimelineContent {
                        Button {
                            withAnimation(.snappy) {
                                proxy.scrollTo("timeline-bottom", anchor: .bottom)
                            }
                        } label: {
                            Label("Jump to latest", systemImage: "arrow.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AwenTheme.textPrimary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(AwenTheme.bgCard, in: Capsule())
                                .overlay(Capsule().strokeBorder(AwenTheme.borderStrong, lineWidth: 1))
                                .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            }

            if !pendingAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(pendingAttachments) { att in
                            HStack(spacing: 5) {
                                Image(systemName: "paperclip")
                                    .font(.caption2)
                                    .foregroundStyle(AwenTheme.accent)
                                Text(att.filename)
                                    .font(.caption)
                                    .foregroundStyle(AwenTheme.textPrimary)
                                Button {
                                    pendingAttachments.removeAll { $0.id == att.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(AwenTheme.textMuted)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(AwenTheme.bgCard, in: Capsule())
                            .overlay(Capsule().strokeBorder(AwenTheme.border, lineWidth: 1))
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
                        .foregroundStyle(AwenTheme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4)
                }
            }

            MentionAutocompleteBar(text: $bindableStore.composerDraft)

            composerBar
        }
        .background(AwenTheme.bgMain.ignoresSafeArea())
        .navigationTitle(store.activeChannel.map { $0.isDM ? $0.name : "#\($0.name)" } ?? "Awen")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(AwenTheme.bgMain, for: .navigationBar)
        #endif
        .toolbar {
            if let ch = store.activeChannel {
                #if os(iOS)
                ToolbarItem(placement: .principal) {
                    channelHeaderTitle(for: ch)
                }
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

    // MARK: - Header Title (clickable DM peer profile or channel details)

    @ViewBuilder
    private func channelHeaderTitle(for ch: Channel) -> some View {
        if let peer = store.dmPeerActor(for: ch) {
            Button {
                store.inspectActor(peer)
            } label: {
                HStack(spacing: 7) {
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
                    Text(peer.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AwenTheme.textPrimary)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("View \(peer.displayName) profile")
        } else {
            Button {
                Task { await store.loadChannelDetails(channelId: ch.id) }
                store.showChannelDetails = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: ch.isGroupDM ? "person.2" : (ch.isPrivate ? "lock.fill" : "number"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AwenTheme.textSecondary)
                    Text(ch.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AwenTheme.textPrimary)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Composer

    private var composerPlaceholder: String {
        guard let ch = store.activeChannel else { return "Message…" }
        if ch.isDM {
            let name = store.dmPeerActor(for: ch)?.displayName ?? ch.name
            return "Message \(name)"
        }
        return "Message #\(ch.name)"
    }

    private var composerBar: some View {
        @Bindable var bindableStore = store
        let canSchedule = !store.composerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && store.activeChannel != nil

        return VStack(spacing: 0) {
            Rectangle()
                .fill(AwenTheme.border)
                .frame(height: 0.5)

            HStack(alignment: .bottom, spacing: 8) {
                PhotosPicker(selection: $selectedPhoto, matching: .images) {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(AwenTheme.textSecondary)
                        .frame(width: 34, height: 34)
                        .background(AwenTheme.bgCard, in: Circle())
                        .overlay(Circle().strokeBorder(AwenTheme.border, lineWidth: 1))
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
                .accessibilityLabel("Attach photo")

                HStack(alignment: .bottom, spacing: 6) {
                    TextField(
                        composerPlaceholder,
                        text: $bindableStore.composerDraft,
                        axis: .vertical
                    )
                    .lineLimit(1 ... 5)
                    .font(.body)
                    .foregroundStyle(AwenTheme.textPrimary)
                    .padding(.vertical, 8)
                    .padding(.leading, 12)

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
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(canSchedule ? AwenTheme.accent : AwenTheme.textMuted)
                            .frame(width: 30, height: 30)
                    }
                    .disabled(!canSchedule)
                    .padding(.bottom, 4)

                    Button {
                        let text = store.composerDraft
                        let ids = pendingAttachments.map(\.id)
                        store.composerDraft = ""
                        pendingAttachments = []
                        Task { await store.sendMessage(text: text, attachmentIds: ids) }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(isComposerEmpty ? AwenTheme.textMuted.opacity(0.6) : AwenTheme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(isComposerEmpty)
                    .padding(.trailing, 5)
                    .padding(.bottom, 4)
                }
                .background(AwenTheme.bgComposer, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(AwenTheme.borderStrong, lineWidth: 1)
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(AwenTheme.bgMain)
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
                .foregroundStyle(isStarred ? AwenTheme.amber : AwenTheme.textSecondary)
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

    // MARK: - Message Row (with Slack-style continuation grouping + clickable profile)

    @ViewBuilder
    private func messageRow(_ msg: Message, isGrouped: Bool, precededByDivider: Bool) -> some View {
        let author = store.actorsById[msg.authorId]
        let displayName = author?.displayName ?? msg.authorId
        let rxList = store.reactionsByMessage[msg.id] ?? []
        let grouped = Dictionary(grouping: rxList, by: \.emoji)
        let isHighlighted = store.highlightedMessageID == msg.id
        let isPinned = store.isMessagePinned(msg.id, in: msg.channelId)
        let isSaved = store.bookmarkedMessageIDs.contains(msg.id)
        let isMine = msg.authorId == store.me?.id

        HStack(alignment: .top, spacing: avatarSpacing) {
            if isGrouped {
                Color.clear
                    .frame(width: avatarSize, height: 1)
            } else if let author {
                Button {
                    store.inspectActor(author)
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
                .accessibilityLabel("View \(author.displayName) profile")
            } else {
                ActorAvatarView(
                    name: displayName,
                    isAgent: false,
                    size: avatarSize,
                    showPresence: false,
                    presenceBorderColor: AwenTheme.bgMain
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                if !isGrouped {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if let author {
                            Button {
                                store.inspectActor(author)
                            } label: {
                                Text(author.displayName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AwenTheme.textPrimary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("View \(author.displayName) profile")
                        } else {
                            Text(displayName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AwenTheme.textPrimary)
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
                            .foregroundStyle(AwenTheme.textMuted)
                        if let editedAt = msg.editedAt, editedAt > 0 {
                            Text("(edited)")
                                .font(.caption2)
                                .foregroundStyle(AwenTheme.textMuted)
                        }
                        if msg.proactive == true {
                            ProactiveMessageBadge()
                        }
                        if isPinned {
                            Image(systemName: "pin.fill")
                                .font(.caption2)
                                .foregroundStyle(AwenTheme.amber)
                        }
                        if isSaved {
                            Image(systemName: "bookmark.fill")
                                .font(.caption2)
                                .foregroundStyle(AwenTheme.accent)
                        }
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
                    .foregroundStyle(AwenTheme.textSecondary)
                }

                if !msg.body.isEmpty {
                    HStack(alignment: .lastTextBaseline, spacing: 6) {
                        Text(.init(msg.body))
                            .font(.body)
                            .foregroundStyle(AwenTheme.textPrimary)
                            .textSelection(.enabled)

                        if isGrouped, let editedAt = msg.editedAt, editedAt > 0 {
                            Text("(edited)")
                                .font(.caption2)
                                .foregroundStyle(AwenTheme.textMuted)
                        }
                        if isGrouped, isSaved {
                            Image(systemName: "bookmark.fill")
                                .font(.caption2)
                                .foregroundStyle(AwenTheme.accent)
                        }
                    }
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
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(AwenTheme.border, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        } else {
                            Label(att.filename, systemImage: "doc")
                                .font(.footnote)
                                .foregroundStyle(AwenTheme.textPrimary)
                                .padding(8)
                                .background(AwenTheme.bgSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(AwenTheme.border, lineWidth: 1)
                                )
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
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(mine ? AwenTheme.accentHover : AwenTheme.textPrimary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(mine ? AwenTheme.accentSoft : AwenTheme.bgSurface, in: Capsule())
                                    .overlay(
                                        Capsule().strokeBorder(
                                            mine ? AwenTheme.accent.opacity(0.6) : AwenTheme.border,
                                            lineWidth: 1
                                        )
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 2)
                }

                // Thread participant summary bar
                if msg.replyCount > 0 {
                    threadSummaryBar(msg)
                        .padding(.top, 2)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, isGrouped ? 2 : (precededByDivider ? 4 : 12))
        .padding(.bottom, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isHighlighted
                ? RoundedRectangle(cornerRadius: 10, style: .continuous).fill(AwenTheme.accentSoft)
                : RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.clear)
        )
        .overlay(
            isHighlighted
                ? RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(AwenTheme.accent, lineWidth: 1.5)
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
            if let author {
                Button {
                    store.inspectActor(author)
                } label: {
                    Label(
                        author.isAgent ? "View Agent Profile" : "View Profile",
                        systemImage: author.isAgent ? "cpu" : "person.crop.circle"
                    )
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
    private func unfurlCard(_ unfurl: LinkUnfurl, message: Message) -> some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 2)
                .fill(AwenTheme.accent)
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        if let site = unfurl.siteName, !site.isEmpty {
                            Text(site)
                                .font(.caption2.bold())
                                .foregroundStyle(AwenTheme.textSecondary)
                        }
                        if let title = unfurl.title, !title.isEmpty {
                            Text(title)
                                .font(.subheadline.bold())
                                .foregroundStyle(AwenTheme.accentHover)
                                .lineLimit(2)
                        } else {
                            Text(unfurl.url)
                                .font(.caption.bold())
                                .foregroundStyle(AwenTheme.accentHover)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    Button {
                        Task { await store.dismissUnfurls(messageId: message.id, channelId: message.channelId) }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(AwenTheme.textMuted)
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss link preview")
                }

                if let desc = unfurl.description, !desc.isEmpty {
                    Text(desc)
                        .font(.caption)
                        .foregroundStyle(AwenTheme.textSecondary)
                        .lineLimit(3)
                }

                if let imageUrlStr = unfurl.imageUrl, let imageUrl = URL(string: imageUrlStr) {
                    AsyncImage(url: imageUrl) { img in
                        img.resizable().scaledToFill()
                    } placeholder: {
                        AwenTheme.bgCard
                    }
                    .frame(maxWidth: 260, maxHeight: 130)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
        .padding(10)
        .background(AwenTheme.bgSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(AwenTheme.border, lineWidth: 1)
        )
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
                            let actor = store.actorsById[pid]
                            ActorAvatarView(
                                name: actor?.displayName ?? pid,
                                avatarUrl: actor?.avatarUrl,
                                isAgent: actor?.isAgent == true,
                                size: 20,
                                showPresence: false
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(AwenTheme.bgMain, lineWidth: 1.5)
                            )
                        }
                    }
                }
                Text("\(msg.replyCount) \(msg.replyCount == 1 ? "reply" : "replies")")
                    .font(.caption.bold())
                    .foregroundStyle(AwenTheme.accentHover)
                if let lastReplyAt = msg.lastReplyAt, lastReplyAt > 0 {
                    Text("· Last reply \(Date(timeIntervalSince1970: TimeInterval(lastReplyAt)), style: .relative) ago")
                        .font(.caption2)
                        .foregroundStyle(AwenTheme.textSecondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(AwenTheme.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
