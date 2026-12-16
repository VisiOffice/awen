import AwenKit
import SwiftUI

// MARK: - Jam sheet

/// The full Jam screen. Closing it only minimizes: the call keeps running (it lives on
/// `AppStore.jamCall`) and `JamCallBar` stays on screen until you leave.
struct JamSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var showAddPeople = false

    /// How long to wait in silence before saying transcription may not be set up.
    private static let transcriptHintDelay: TimeInterval = 20

    private var call: LiveKitJamController { store.jamCall }

    private let gridColumns = [GridItem(.adaptive(minimum: 150), spacing: 10)]

    var body: some View {
        NavigationStack {
            Group {
                if let joined = store.joinedJam {
                    content(joined)
                } else {
                    ContentUnavailableView(
                        "Not in a Sync",
                        systemImage: "waveform.slash",
                        description: Text("Start one from any channel with the waveform button.")
                    )
                }
            }
            .navigationTitle("Sync")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .accessibilityLabel("Minimize. You stay in the Sync")
                }
            }
        }
        .presentationDragIndicator(.visible)
        .sheet(isPresented: $showAddPeople) {
            if let ch = store.joinedJamChannel {
                ChannelAddPeopleSheet(channel: ch)
            }
        }
    }

    @ViewBuilder
    private func content(_ joined: JamJoinResponse) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header(joined)
                    people
                    transcript
                }
                .padding(16)
            }
            controls
        }
    }

    // MARK: Header

    private func header(_ joined: JamJoinResponse) -> some View {
        let jam = joined.jam
        return VStack(alignment: .leading, spacing: 6) {
            Text(jam.title.isEmpty ? "Sync" : jam.title)
                .font(.title2.bold())
            HStack(spacing: 6) {
                Circle()
                    .fill(call.isConnected ? Color.green : (call.isConnecting ? Color.orange : Color.gray))
                    .frame(width: 8, height: 8)
                Text(statusText)
                if let ch = store.joinedJamChannel {
                    Text("· \(ch.isDM ? (store.dmPeerActor(for: ch)?.displayName ?? ch.name) : "#\(ch.name)")")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)

            if let err = call.errorMessage {
                HStack {
                    Text(err)
                        .font(.footnote)
                        .foregroundStyle(.red)
                    Spacer()
                    Button("Retry") {
                        Task { await call.connect(url: joined.livekitUrl, token: joined.token) }
                    }
                    .font(.footnote.bold())
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statusText: String {
        if call.isConnected { return "Connected" }
        if call.isConnecting { return "Connecting…" }
        return "Not connected"
    }

    // MARK: People

    @ViewBuilder
    private var people: some View {
        if call.isConnected && call.participants.count <= 1 && call.videoTiles.isEmpty {
            aloneCard
        } else if !call.videoTiles.isEmpty {
            LazyVGrid(columns: gridColumns, spacing: 10) {
                ForEach(call.videoTiles) { JamVideoTileView(tile: $0) }
            }
        } else if !call.participants.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(call.participants.count) in this Sync")
                    .font(.subheadline.weight(.semibold))
                FlowChips(names: call.participants)
            }
        }
    }

    private var aloneCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("You're the only one here", systemImage: "person.wave.2")
                .font(.headline)
            Text(aloneExplanation)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let ch = store.joinedJamChannel, !ch.isDM {
                Button {
                    showAddPeople = true
                } label: {
                    Label("Add people to #\(ch.name)", systemImage: "person.badge.plus")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .padding(.top, 2)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.green.opacity(0.25), lineWidth: 1)
        )
    }

    private var aloneExplanation: String {
        let mic = call.isMicEnabled ? "Your mic is on, so they'll hear you as soon as they join." : "Your mic is muted."
        if let ch = store.joinedJamChannel {
            let place = ch.isDM ? "This conversation" : "Everyone in #\(ch.name)"
            return "\(place) can see this Sync is live and join from the channel. \(mic)"
        }
        return "Others can join from the channel. \(mic)"
    }

    // MARK: Transcript

    private var transcript: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Transcript")
                .font(.subheadline.weight(.semibold))

            if store.jamTranscripts.isEmpty {
                TimelineView(.periodic(from: .now, by: 5)) { context in
                    transcriptPlaceholder(now: context.date)
                }
            } else {
                ForEach(store.jamTranscripts) { tr in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tr.speakerLabel)
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        Text(tr.text)
                            .font(.subheadline)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func transcriptPlaceholder(now: Date) -> some View {
        let waited = call.connectedAt.map { now.timeIntervalSince($0) } ?? 0
        if waited > Self.transcriptHintDelay {
            Label {
                Text("Nothing transcribed yet. If people are talking, live transcription probably isn't set up on this server. The call itself still works.")
            } icon: {
                Image(systemName: "text.badge.xmark")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        } else {
            Label("Listening… What people say will appear here.", systemImage: "waveform")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Controls

    private var controls: some View {
        VStack(spacing: 12) {
            HStack(spacing: 22) {
                roundButton(
                    call.isMicEnabled ? "Mute" : "Unmute",
                    systemImage: call.isMicEnabled ? "mic.fill" : "mic.slash.fill",
                    active: call.isMicEnabled
                ) { Task { await call.toggleMicrophone() } }
                .keyboardShortcut(.space, modifiers: [.command, .shift])

                roundButton(
                    "Camera",
                    systemImage: call.isCameraEnabled ? "video.fill" : "video.slash.fill",
                    active: call.isCameraEnabled
                ) { Task { await call.toggleCamera() } }

                roundButton(
                    "Screen",
                    systemImage: "rectangle.inset.filled.and.person.filled",
                    active: call.isScreenShareEnabled
                ) { Task { await call.toggleScreenShare() } }

                roundButton("Leave", systemImage: "phone.down.fill", active: true, tint: .red) {
                    store.leaveJam()
                }
            }

            Button("End Sync for everyone", role: .destructive) {
                Task {
                    await store.endJoinedJam()
                    dismiss()
                }
            }
            .font(.footnote)
        }
        .padding(.top, 12)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private func roundButton(
        _ title: String,
        systemImage: String,
        active: Bool,
        tint: Color = .indigo,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.title3)
                    .foregroundStyle(active ? .white : .primary)
                    .frame(width: 54, height: 54)
                    .background(active ? tint : Color.secondary.opacity(0.18), in: Circle())
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .disabled(!call.isConnected && title != "Leave")
    }
}

/// Participant names as wrapping chips.
private struct FlowChips: View {
    let names: [String]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { chips }
            VStack(alignment: .leading, spacing: 6) { chips }
        }
    }

    private var chips: some View {
        ForEach(names, id: \.self) { name in
            Label(name, systemImage: "person.wave.2")
                .font(.caption)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.green.opacity(0.16), in: Capsule())
                .foregroundStyle(.green)
        }
    }
}

// MARK: - In-call bar

/// A compact "you're in a Sync" bar, shown above the tab bar on every screen while the
/// Jam sheet is minimized. Tap to reopen the sheet; mute or leave right from the bar.
struct JamCallBar: View {
    @Environment(AppStore.self) private var store

    private var call: LiveKitJamController { store.jamCall }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                store.showJamSheet = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "waveform")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.green)
                        .symbolEffect(.variableColor.iterative, isActive: call.isConnected)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        subtitle
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("In \(title). Open Sync")

            Button {
                Task { await call.toggleMicrophone() }
            } label: {
                Image(systemName: call.isMicEnabled ? "mic.fill" : "mic.slash.fill")
                    .frame(width: 36, height: 36)
                    .background(Color.secondary.opacity(0.18), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!call.isConnected)
            .accessibilityLabel(call.isMicEnabled ? "Mute" : "Unmute")

            Button {
                store.leaveJam()
            } label: {
                Image(systemName: "phone.down.fill")
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Color.red, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Leave Sync")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.green.opacity(0.35), lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
    }

    private var title: String {
        guard let ch = store.joinedJamChannel else { return store.joinedJam?.jam.title ?? "Sync" }
        if ch.isDM { return store.dmPeerActor(for: ch)?.displayName ?? ch.name }
        return "#\(ch.name)"
    }

    @ViewBuilder
    private var subtitle: some View {
        if call.isConnected, let since = call.connectedAt {
            let count = call.participants.count
            HStack(spacing: 4) {
                Text(count <= 1 ? "Only you" : "\(count) people")
                Text("·")
                Text(since, style: .timer)
                    .monospacedDigit()
            }
        } else if call.isConnecting {
            Text("Connecting…")
        } else {
            Text("Not connected")
        }
    }
}

extension View {
    /// Pins the in-call bar to the bottom of this screen while you're in a Jam and the
    /// Jam sheet is closed.
    func jamCallBar() -> some View {
        modifier(JamCallBarInset())
    }
}

private struct JamCallBarInset: ViewModifier {
    @Environment(AppStore.self) private var store

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if store.joinedJam != nil && !store.showJamSheet {
                JamCallBar()
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: store.joinedJam == nil || store.showJamSheet)
    }
}
