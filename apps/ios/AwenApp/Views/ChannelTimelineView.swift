import AwenKit
import PhotosUI
import SwiftUI

struct ChannelTimelineView: View {
    @Environment(AppStore.self) private var store
    @State private var draft = ""
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var pendingAttachments: [Attachment] = []
    @State private var openThreadRoot: Message?

    private let quickEmojis = ["👍", "🚀", "🔥", "👀", "✅"]

    var body: some View {
        @Bindable var bindableStore = store
        VStack(spacing: 0) {
            if let ch = store.activeChannel, let liveJam = store.activeJamByChannel[ch.id] {
                HStack {
                    Label("\(liveJam.title) is live", systemImage: "waveform")
                        .font(.footnote.bold())
                        .foregroundStyle(.green)
                    Spacer()
                    Button("Join Jam") {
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
                        ForEach(store.activeMessages) { msg in
                            messageRow(msg).id(msg.id)
                        }
                    }
                    .padding(14)
                }
                .onChange(of: store.activeMessages.count) {
                    if let last = store.activeMessages.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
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
                    store.activeChannel.map { "Message \($0.isDM ? $0.name : "#\($0.name)")" } ?? "Message...",
                    text: $draft,
                    axis: .vertical
                )
                .lineLimit(1 ... 5)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18))

                Button {
                    let text = draft
                    let ids = pendingAttachments.map(\.id)
                    draft = ""
                    pendingAttachments = []
                    Task { await store.sendMessage(text: text, attachmentIds: ids) }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .foregroundStyle(draft.trimmingCharacters(in: .whitespaces).isEmpty && pendingAttachments.isEmpty ? .gray : .indigo)
                }
                .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty && pendingAttachments.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)
        }
        .navigationTitle(store.activeChannel.map { $0.isDM ? $0.name : "#\($0.name)" } ?? "Awen")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if store.activeChannel != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task {
                            await store.startOrJoinJam()
                            store.showJamSheet = true
                        }
                    } label: {
                        Image(systemName: "waveform")
                    }
                }
            }
        }
        .sheet(item: $openThreadRoot) { root in
            ThreadSheetView(root: root)
        }
        .sheet(isPresented: $bindableStore.showJamSheet) {
            JamSheetView()
        }
    }

    @ViewBuilder
    private func messageRow(_ msg: Message) -> some View {
        let author = store.actorsById[msg.authorId]
        let rxList = store.reactionsByMessage[msg.id] ?? []
        let grouped = Dictionary(grouping: rxList, by: \.emoji)

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(author?.displayName ?? msg.authorId)
                    .font(.subheadline.bold())
                if author?.isAgent == true {
                    Text("AGENT")
                        .font(.caption2.bold())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.cyan.opacity(0.2), in: Capsule())
                        .foregroundStyle(.cyan)
                }
                Text(Date(timeIntervalSince1970: TimeInterval(msg.createdAt)), style: .time)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if !msg.body.isEmpty {
                Text(.init(msg.body))
                    .font(.body)
                    .textSelection(.enabled)
            }

            if let atts = msg.attachments, !atts.isEmpty {
                ForEach(atts) { att in
                    if att.isImage, let urlStr = att.downloadUrl, let url = URL(string: urlStr) {
                        AsyncImage(url: url) { img in
                            img.resizable().scaledToFit()
                        } placeholder: {
                            ProgressView()
                        }
                        .frame(maxHeight: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    } else {
                        Label(att.filename, systemImage: "doc")
                            .font(.footnote)
                            .padding(8)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }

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

                if msg.replyCount > 0 {
                    Button {
                        openThreadRoot = msg
                    } label: {
                        Label("\(msg.replyCount)", systemImage: "bubble.right")
                            .font(.caption)
                            .foregroundStyle(.indigo)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu {
            ForEach(quickEmojis, id: \.self) { emoji in
                Button("React \(emoji)") {
                    Task { await store.toggleReaction(messageId: msg.id, emoji: emoji) }
                }
            }
            Button {
                openThreadRoot = msg
            } label: {
                Label("Reply in Thread", systemImage: "bubble.right")
            }
        }
    }
}
