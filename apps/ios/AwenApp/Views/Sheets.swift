import AwenKit
import SwiftUI

struct ThreadSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let root: Message

    @State private var replies: [Message] = []
    @State private var draft = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                List {
                    Section("Thread") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(store.actorsById[root.authorId]?.displayName ?? root.authorId).font(.subheadline.bold())
                            Text(root.body)
                        }
                    }
                    Section("Replies (\(replies.count))") {
                        ForEach(replies) { reply in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(store.actorsById[reply.authorId]?.displayName ?? reply.authorId).font(.caption.bold())
                                Text(reply.body).font(.body)
                            }
                        }
                    }
                }

                HStack {
                    TextField("Reply...", text: $draft)
                        .textFieldStyle(.roundedBorder)
                    Button("Send") {
                        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { return }
                        draft = ""
                        Task {
                            if let sent = await store.sendReply(rootId: root.id, body: text) {
                                replies.append(sent)
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
            }
            .navigationTitle("Thread")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .task { replies = await store.listReplies(rootId: root.id) }
        }
    }
}

struct JamSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var audio = LiveKitJamController()

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if let jam = store.joinedJam {
                    VStack(spacing: 6) {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(audio.isConnected ? Color.green : (audio.isConnecting ? Color.orange : Color.gray))
                                .frame(width: 9, height: 9)
                            Text(jam.jam.title).font(.headline)
                        }
                        Text(
                            audio.isConnected
                                ? "Connected · \(audio.participants.count) in Jam"
                                : (audio.isConnecting ? "Connecting to LiveKit..." : "Audio disconnected")
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        if !audio.participants.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(audio.participants, id: \.self) { name in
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

                        if let err = audio.errorMessage {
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

                    HStack(spacing: 10) {
                        Button {
                            Task { await audio.toggleMicrophone() }
                        } label: {
                            Label(
                                audio.isMicEnabled ? "Mute" : "Unmute",
                                systemImage: audio.isMicEnabled ? "mic.fill" : "mic.slash.fill"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(audio.isMicEnabled ? .indigo : .gray)
                        .disabled(!audio.isConnected)

                        Button("Leave") {
                            Task {
                                await audio.disconnect()
                                store.joinedJam = nil
                                dismiss()
                            }
                        }
                        .buttonStyle(.bordered)

                        Button("End Jam", role: .destructive) {
                            Task {
                                await audio.disconnect()
                                await store.endJoinedJam()
                                dismiss()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding()
                    .task(id: jam.jam.id) {
                        await audio.connect(url: jam.livekitUrl, token: jam.token)
                    }
                    .onDisappear {
                        Task { await audio.disconnect() }
                    }
                } else {
                    ContentUnavailableView("No Active Jam", systemImage: "waveform.slash")
                }
            }
            .navigationTitle("Live Jam")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Close") { dismiss() } }
            }
        }
    }
}

struct SearchSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var hits: [SearchHit] = []

    var body: some View {
        NavigationStack {
            List(hits) { hit in
                Button {
                    Task {
                        await store.selectChannel(hit.channelId)
                        dismiss()
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(hit.source == "jam_transcript" ? "Jam Transcript" : "Message")
                            .font(.caption2.bold())
                            .foregroundStyle(hit.source == "jam_transcript" ? .green : .indigo)
                        Text(hit.snippet).font(.subheadline).foregroundStyle(.primary)
                    }
                }
            }
            .searchable(text: $query, prompt: "Search messages & Jam transcripts")
            .onChange(of: query) { _, val in
                let q = val.trimmingCharacters(in: .whitespaces)
                guard !q.isEmpty else { hits = []; return }
                Task { hits = await store.search(query: q) }
            }
            .navigationTitle("Search")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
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
                    .textInputAutocapitalization(.never)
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
