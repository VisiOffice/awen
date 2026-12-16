import Foundation
import Observation
import SwiftUI
#if canImport(LiveKit)
import LiveKit
#endif

struct JamVideoTile: Identifiable {
    let id: String
    let participantName: String
    let isLocal: Bool
    let isScreenShare: Bool
    #if canImport(LiveKit)
    let videoTrack: VideoTrack?
    #endif
}

struct JamVideoTileView: View {
    let tile: JamVideoTile

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            #if canImport(LiveKit)
            if let track = tile.videoTrack {
                SwiftUIVideoView(track, layoutMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
            } else {
                placeholderTile
            }
            #else
            placeholderTile
            #endif

            HStack(spacing: 4) {
                if tile.isScreenShare {
                    Image(systemName: "rectangle.inset.filled.and.person.filled")
                        .font(.caption2)
                }
                Text(tile.participantName)
                    .font(.caption2.bold())
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.black.opacity(0.65), in: Capsule())
            .foregroundStyle(.white)
            .padding(8)
        }
        .frame(height: tile.isScreenShare ? 200 : 140)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(tile.isScreenShare ? Color.cyan.opacity(0.6) : Color.white.opacity(0.12), lineWidth: 1)
        )
    }

    private var placeholderTile: some View {
        ZStack {
            Color.white.opacity(0.06)
            VStack(spacing: 6) {
                Image(systemName: tile.isScreenShare ? "rectangle.on.rectangle" : "person.wave.2.fill")
                    .font(.title2)
                    .foregroundStyle(tile.isScreenShare ? .cyan : .indigo)
                Text(tile.participantName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(8)
        }
    }
}

#if canImport(LiveKit)
@Observable
@MainActor
final class LiveKitJamController: NSObject, RoomDelegate {
    var isConnecting = false
    var isConnected = false
    var isMicEnabled = false
    var isCameraEnabled = false
    var isScreenShareEnabled = false
    var participants: [String] = []
    var videoTiles: [JamVideoTile] = []
    var errorMessage: String?
    /// When this device joined the call; drives the elapsed timer and transcript hints.
    var connectedAt: Date?

    private var room: Room?

    func connect(url: String, token: String) async {
        await disconnect()
        isConnecting = true
        errorMessage = nil

        let lkRoom = Room(delegate: self)
        self.room = lkRoom

        do {
            try await lkRoom.connect(url: url, token: token)
            isConnected = true
            isConnecting = false
            connectedAt = Date()
            try await lkRoom.localParticipant.setMicrophone(enabled: true)
            isMicEnabled = true
            isCameraEnabled = false
            isScreenShareEnabled = false
            refreshParticipantsAndTracks()
        } catch {
            isConnecting = false
            isConnected = false
            errorMessage = error.localizedDescription
        }
    }

    func toggleMicrophone() async {
        guard let room, isConnected else { return }
        let next = !isMicEnabled
        do {
            try await room.localParticipant.setMicrophone(enabled: next)
            isMicEnabled = next
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func toggleCamera() async {
        guard let room, isConnected else { return }
        let next = !isCameraEnabled
        do {
            try await room.localParticipant.setCamera(enabled: next)
            isCameraEnabled = next
            refreshParticipantsAndTracks()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func toggleScreenShare() async {
        guard let room, isConnected else { return }
        let next = !isScreenShareEnabled
        do {
            try await room.localParticipant.setScreenShare(enabled: next)
            isScreenShareEnabled = next
            refreshParticipantsAndTracks()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func disconnect() async {
        if let room {
            await room.disconnect()
        }
        room = nil
        isConnected = false
        isConnecting = false
        isMicEnabled = false
        isCameraEnabled = false
        isScreenShareEnabled = false
        participants = []
        videoTiles = []
        connectedAt = nil
    }

    private func refreshParticipantsAndTracks() {
        guard let room else {
            participants = []
            videoTiles = []
            return
        }

        var names: [String] = []
        var tiles: [JamVideoTile] = []

        let localLabel: String
        if let localName = room.localParticipant.name, !localName.isEmpty {
            localLabel = "\(localName) (You)"
        } else {
            localLabel = "You"
        }
        names.append(localLabel)

        for pub in room.localParticipant.videoTracks {
            if let track = pub.track as? VideoTrack, !pub.isMuted {
                let isScreen = pub.source == .screenShareVideo
                tiles.append(
                    JamVideoTile(
                        id: "local-\(pub.sid.stringValue)",
                        participantName: isScreen ? "\(localLabel) · Screen" : localLabel,
                        isLocal: true,
                        isScreenShare: isScreen,
                        videoTrack: track
                    )
                )
            }
        }

        for (_, p) in room.remoteParticipants {
            let label = p.name ?? p.identity?.stringValue ?? "Participant"
            names.append(label)
            for pub in p.videoTracks {
                if let track = pub.track as? VideoTrack, !pub.isMuted {
                    let isScreen = pub.source == .screenShareVideo
                    tiles.append(
                        JamVideoTile(
                            id: "remote-\(pub.sid.stringValue)",
                            participantName: isScreen ? "\(label) · Screen" : label,
                            isLocal: false,
                            isScreenShare: isScreen,
                            videoTrack: track
                        )
                    )
                }
            }
        }

        // Put screen shares first so they are prominently visible.
        tiles.sort { lhs, rhs in
            if lhs.isScreenShare != rhs.isScreenShare { return lhs.isScreenShare }
            return lhs.participantName < rhs.participantName
        }

        participants = names
        videoTiles = tiles
    }

    nonisolated func room(_ room: Room, participantDidConnect participant: RemoteParticipant) {
        Task { @MainActor in self.refreshParticipantsAndTracks() }
    }

    nonisolated func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        Task { @MainActor in self.refreshParticipantsAndTracks() }
    }

    nonisolated func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor in self.refreshParticipantsAndTracks() }
    }

    nonisolated func room(_ room: Room, participant: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor in self.refreshParticipantsAndTracks() }
    }

    nonisolated func room(_ room: Room, participant: LocalParticipant, didPublishTrack publication: LocalTrackPublication) {
        Task { @MainActor in self.refreshParticipantsAndTracks() }
    }

    nonisolated func room(_ room: Room, participant: LocalParticipant, didUnpublishTrack publication: LocalTrackPublication) {
        Task { @MainActor in self.refreshParticipantsAndTracks() }
    }

    nonisolated func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        Task { @MainActor in
            self.isConnected = false
            self.connectedAt = nil
            self.isMicEnabled = false
            self.isCameraEnabled = false
            self.isScreenShareEnabled = false
            self.participants = []
            self.videoTiles = []
            if let error { self.errorMessage = error.localizedDescription }
        }
    }
}
#else
@Observable
@MainActor
final class LiveKitJamController {
    var isConnecting = false
    var isConnected = false
    var isMicEnabled = false
    var isCameraEnabled = false
    var isScreenShareEnabled = false
    var participants: [String] = []
    var videoTiles: [JamVideoTile] = []
    var errorMessage: String?
    /// When this device joined the call; drives the elapsed timer and transcript hints.
    var connectedAt: Date?

    func connect(url: String, token: String) async {
        isConnecting = false
        isConnected = false
        participants = ["You"]
        videoTiles = [
            JamVideoTile(id: "local-fallback", participantName: "You", isLocal: true, isScreenShare: false),
        ]
        errorMessage = "LiveKit SDK is not linked in this build."
    }

    func toggleMicrophone() async {
        guard isConnected else { return }
        isMicEnabled.toggle()
    }

    func toggleCamera() async {
        guard isConnected else { return }
        isCameraEnabled.toggle()
    }

    func toggleScreenShare() async {
        guard isConnected else { return }
        isScreenShareEnabled.toggle()
    }

    func disconnect() async {
        isConnecting = false
        isConnected = false
        isMicEnabled = false
        isCameraEnabled = false
        isScreenShareEnabled = false
        participants = []
        videoTiles = []
        connectedAt = nil
    }
}
#endif
