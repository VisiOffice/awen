import Foundation
import LiveKit
import Observation

@Observable
@MainActor
final class LiveKitJamController: NSObject, RoomDelegate {
    var isConnecting = false
    var isConnected = false
    var isMicEnabled = false
    var participants: [String] = []
    var errorMessage: String?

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
            try await lkRoom.localParticipant.setMicrophone(enabled: true)
            isMicEnabled = true
            refreshParticipants()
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

    func disconnect() async {
        if let room {
            await room.disconnect()
        }
        room = nil
        isConnected = false
        isConnecting = false
        isMicEnabled = false
        participants = []
    }

    private func refreshParticipants() {
        guard let room else {
            participants = []
            return
        }
        var names: [String] = []
        if let localName = room.localParticipant.name, !localName.isEmpty {
            names.append("\(localName) (You)")
        } else {
            names.append("You")
        }
        for (_, p) in room.remoteParticipants {
            names.append(p.name ?? p.identity?.stringValue ?? "Participant")
        }
        participants = names
    }

    nonisolated func room(_ room: Room, participantDidConnect participant: RemoteParticipant) {
        Task { @MainActor in self.refreshParticipants() }
    }

    nonisolated func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        Task { @MainActor in self.refreshParticipants() }
    }

    nonisolated func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        Task { @MainActor in
            self.isConnected = false
            self.isMicEnabled = false
            self.participants = []
            if let error { self.errorMessage = error.localizedDescription }
        }
    }
}
