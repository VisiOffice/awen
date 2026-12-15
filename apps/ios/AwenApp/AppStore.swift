import AuthenticationServices
import AwenKit
import Foundation
import Observation
import SwiftUI
import UIKit
import UserNotifications

@Observable
@MainActor
final class AppStore {
    static let defaultServerURL = "https://chat.visioffice.app"

    var serverURLString: String = AppStore.defaultServerURL
    var isSignedIn = false
    var isBusy = false
    var errorMessage: String?

    var me: Actor?
    var workspaces: [Workspace] = []
    var activeWorkspace: Workspace?
    var actors: [Actor] = []
    var channels: [Channel] = []
    var activeChannelId: String?

    var messagesByChannel: [String: [Message]] = [:]
    var reactionsByMessage: [String: [Reaction]] = [:]
    var unreadByChannel: [String: Int] = [:]
    var activeJamByChannel: [String: Jam] = [:]
    var joinedJam: JamJoinResponse?
    var jamTranscripts: [JamTranscript] = []
    var wsStatus: AwenSocketStatus = .disconnected
    var typingByChannel: [String: Set<String>] = [:]

    // Navigation & Slack-compatible hotkey sheet state
    var showQuickSwitcher = false
    var quickSwitcherDMsOnly = false
    var showSearch = false
    var showNewChannel = false
    var showShortcuts = false
    var showJamSheet = false
    var sidebarVisibility: NavigationSplitViewVisibility = .automatic

    private var client: AwenClient?
    private var socket: AwenSocket?
    private var storedSession: StoredSession?
    private var authAnchor = WebAuthAnchor()
    private var hasBooted = false

    var actorsById: [String: Actor] {
        Dictionary(uniqueKeysWithValues: actors.map { ($0.id, $0) })
    }

    var activeChannel: Channel? {
        guard let id = activeChannelId else { return nil }
        return channels.first { $0.id == id }
    }

    var activeMessages: [Message] {
        guard let id = activeChannelId else { return [] }
        return messagesByChannel[id] ?? []
    }

    var orderedChannels: [Channel] {
        channels.filter { !$0.isDM } + channels.filter(\.isDM)
    }

    func selectAdjacentChannel(delta: Int, unreadOnly: Bool = false) async {
        let list = orderedChannels
        guard !list.isEmpty else { return }
        let curIdx = list.firstIndex(where: { $0.id == activeChannelId }) ?? 0
        if unreadOnly {
            for step in 1 ... list.count {
                let idx = (curIdx + delta * step + list.count * 2) % list.count
                let candidate = list[idx]
                if (unreadByChannel[candidate.id] ?? 0) > 0 {
                    await selectChannel(candidate.id)
                    return
                }
            }
            return
        }
        let nextIdx = (curIdx + delta + list.count) % list.count
        await selectChannel(list[nextIdx].id)
    }

    func switchWorkspace(index: Int) async {
        guard index >= 0, index < workspaces.count else { return }
        let target = workspaces[index]
        guard target.id != activeWorkspace?.id else { return }
        await switchWorkspace(target)
    }

    func markActiveChannelRead() async {
        guard let cid = activeChannelId else { return }
        unreadByChannel.removeValue(forKey: cid)
        if let client, let lastSeq = messagesByChannel[cid]?.last?.seq, lastSeq > 0 {
            try? await client.markRead(channelId: cid, lastReadSeq: lastSeq)
        }
    }

    func markAllChannelsRead() async {
        let unreadIds = unreadByChannel.filter { $0.value > 0 }.map(\.key)
        unreadByChannel.removeAll()
        guard let client else { return }
        for cid in unreadIds {
            if let lastSeq = messagesByChannel[cid]?.last?.seq, lastSeq > 0 {
                try? await client.markRead(channelId: cid, lastReadSeq: lastSeq)
            }
        }
    }

    func toggleJamInActiveChannel() async {
        if joinedJam != nil || showJamSheet {
            joinedJam = nil
            showJamSheet = false
            return
        }
        await startOrJoinJam()
        if joinedJam != nil {
            showJamSheet = true
        }
    }

    func toggleSidebar() {
        sidebarVisibility = (sidebarVisibility == .detailOnly) ? .all : .detailOnly
    }

    func bootIfNeeded() async {
        guard !hasBooted else { return }
        hasBooted = true
        if let saved = KeychainStore.load(), let url = URL(string: saved.serverURL) {
            self.storedSession = saved
            self.serverURLString = saved.serverURL
            self.client = AwenClient(baseURL: url, token: saved.deviceToken, workspaceId: saved.activeWorkspaceId)
            self.isSignedIn = true
            await loadWorkspace(workspaceId: saved.activeWorkspaceId)
        }
    }

    func startOIDCSignIn() async {
        errorMessage = nil
        guard let baseURL = URL(string: serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let loginURL = AwenClient.nativeLoginURL(baseURL: baseURL) else {
            errorMessage = "Enter a valid server URL."
            return
        }

        isBusy = true
        defer { isBusy = false }

        do {
            let callbackURL: URL = try await withCheckedThrowingContinuation { cont in
                let session = ASWebAuthenticationSession(url: loginURL, callbackURLScheme: "awen") { url, err in
                    if let err {
                        cont.resume(throwing: err)
                    } else if let url {
                        cont.resume(returning: url)
                    } else {
                        cont.resume(throwing: AwenAPIError.invalidURL)
                    }
                }
                session.presentationContextProvider = authAnchor
                session.prefersEphemeralWebBrowserSession = false
                session.start()
            }
            await handleCallbackURL(callbackURL)
        } catch {
            if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                errorMessage = error.localizedDescription
            }
        }
    }

    func signInWithToken(token: String) async {
        errorMessage = nil
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty,
              let baseURL = URL(string: serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            errorMessage = "Server URL and token are required."
            return
        }
        isBusy = true
        defer { isBusy = false }

        let session = StoredSession(serverURL: baseURL.absoluteString, deviceToken: cleanToken)
        KeychainStore.save(session)
        self.storedSession = session
        self.client = AwenClient(baseURL: baseURL, token: cleanToken)
        self.isSignedIn = true
        await loadWorkspace(workspaceId: nil)
    }

    func handleCallbackURL(_ url: URL) async {
        guard url.scheme == "awen",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let code = comps.queryItems?.first(where: { $0.name == "code" })?.value,
              !code.isEmpty,
              let baseURL = URL(string: serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return
        }

        isBusy = true
        defer { isBusy = false }

        do {
            let tempClient = AwenClient(baseURL: baseURL, token: "")
            let exchanged = try await tempClient.exchangeNativeCode(
                code: code,
                platform: "ios",
                label: UIDevice.current.name
            )
            let initialWs = exchanged.workspaces.first?.id
            let saved = StoredSession(
                serverURL: baseURL.absoluteString,
                deviceToken: exchanged.deviceToken,
                deviceTokenId: exchanged.deviceTokenId,
                activeWorkspaceId: initialWs
            )
            KeychainStore.save(saved)
            self.storedSession = saved
            self.workspaces = exchanged.workspaces
            self.client = AwenClient(baseURL: baseURL, token: exchanged.deviceToken, workspaceId: initialWs)
            self.isSignedIn = true
            await loadWorkspace(workspaceId: initialWs)
            requestPushNotifications()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func switchWorkspace(_ workspace: Workspace) async {
        guard let client else { return }
        client.workspaceId = workspace.id
        if let saved = storedSession {
            let updated = StoredSession(
                serverURL: saved.serverURL,
                deviceToken: saved.deviceToken,
                deviceTokenId: saved.deviceTokenId,
                activeWorkspaceId: workspace.id
            )
            KeychainStore.save(updated)
            storedSession = updated
        }
        joinedJam = nil
        activeChannelId = nil
        await loadWorkspace(workspaceId: workspace.id)
    }

    func loadWorkspace(workspaceId: String?) async {
        guard let client else { return }
        do {
            let meRes = try await client.getMe(workspaceId: workspaceId)
            self.me = meRes.actor
            self.activeWorkspace = meRes.workspace
            if let wsList = meRes.workspaces, !wsList.isEmpty {
                self.workspaces = wsList
            } else {
                self.workspaces = [meRes.workspace]
            }
            client.workspaceId = meRes.workspace.id

            async let actorsReq = client.listActors(workspaceId: meRes.workspace.id)
            async let channelsReq = client.listChannels(workspaceId: meRes.workspace.id)
            let (loadedActors, loadedChannels) = try await (actorsReq, channelsReq)
            self.actors = loadedActors
            self.channels = loadedChannels.sorted { $0.name < $1.name }

            var unread: [String: Int] = [:]
            for ch in loadedChannels {
                if let u = ch.unreadCount, u > 0 { unread[ch.id] = u }
            }
            self.unreadByChannel = unread

            if let first = loadedChannels.first(where: { $0.name == "general" }) ?? loadedChannels.first {
                await selectChannel(first.id)
            }

            await connectSocket(workspaceId: meRes.workspace.id, channelIds: loadedChannels.map(\.id))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func selectChannel(_ channelId: String) async {
        activeChannelId = channelId
        unreadByChannel.removeValue(forKey: channelId)
        guard let client else { return }
        do {
            async let msgsReq = client.listMessages(channelId: channelId, limit: 100)
            async let jamReq = client.getActiveJam(channelId: channelId)
            let (msgs, jamRes) = try await (msgsReq, jamReq)
            messagesByChannel[channelId] = msgs
            for m in msgs {
                if let rx = m.reactions { reactionsByMessage[m.id] = rx }
            }
            activeJamByChannel[channelId] = jamRes.active ? jamRes.jam : nil
            if let lastSeq = msgs.last?.seq, lastSeq > 0 {
                try? await client.markRead(channelId: channelId, lastReadSeq: lastSeq)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func sendMessage(text: String, attachmentIds: [String] = []) async {
        guard let client, let channelId = activeChannelId else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachmentIds.isEmpty else { return }

        // Basic client-side slash commands matching web (/shrug, /me, /topic, /jam, /dm)
        if trimmed.hasPrefix("/") && attachmentIds.isEmpty {
            if await handleSlashCommand(trimmed) { return }
        }

        do {
            let created = try await client.postMessage(channelId: channelId, body: trimmed, attachmentIds: attachmentIds)
            appendMessage(created)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func handleSlashCommand(_ raw: String) async -> Bool {
        guard let client, let activeChannel, let activeWorkspace else { return false }
        let parts = raw.dropFirst().split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard let cmd = parts.first?.lowercased() else { return false }
        let arg = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""

        switch cmd {
        case "shrug":
            let body = arg.isEmpty ? "¯\\_(ツ)_/¯" : "\(arg) ¯\\_(ツ)_/¯"
            if let msg = try? await client.postMessage(channelId: activeChannel.id, body: body) {
                appendMessage(msg)
            }
            return true
        case "me":
            guard !arg.isEmpty else { return true }
            if let msg = try? await client.postMessage(channelId: activeChannel.id, body: "*\(arg)*") {
                appendMessage(msg)
            }
            return true
        case "topic":
            guard !arg.isEmpty else { return true }
            let next = arg.lowercased() == "clear" ? "" : arg
            if let updated = try? await client.updateChannel(channelId: activeChannel.id, topic: next) {
                channels = channels.map { $0.id == updated.id ? updated : $0 }
            }
            return true
        case "jam":
            await startOrJoinJam(title: arg)
            return true
        case "dm", "msg":
            let handle = arg.replacingOccurrences(of: "@", with: "").split(separator: " ").first?.lowercased() ?? ""
            if let target = actors.first(where: { $0.handle.lowercased() == handle && $0.id != me?.id }) {
                await openDM(with: target)
            }
            return true
        default:
            return false
        }
    }

    func uploadPhotoData(_ data: Data, filename: String = "photo.jpg", mimeType: String = "image/jpeg") async -> Attachment? {
        guard let client, let channelId = activeChannelId else { return nil }
        do {
            let res = try await client.uploadFile(channelId: channelId, filename: filename, mimeType: mimeType, data: data)
            return res.attachment
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func toggleReaction(messageId: String, emoji: String) async {
        guard let client, let me else { return }
        let list = reactionsByMessage[messageId] ?? []
        let hasMine = list.contains { $0.actorId == me.id && $0.emoji == emoji }
        do {
            if hasMine {
                try await client.removeReaction(messageId: messageId, emoji: emoji)
            } else {
                _ = try await client.addReaction(messageId: messageId, emoji: emoji)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func openDM(with actor: Actor) async {
        guard let client, let ws = activeWorkspace, actor.id != me?.id else { return }
        do {
            let dm = try await client.createOrGetDM(workspaceId: ws.id, participantActorIds: [actor.id])
            if !channels.contains(where: { $0.id == dm.id }) {
                channels.append(dm)
            }
            await selectChannel(dm.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func createChannel(name: String, isPrivate: Bool, topic: String) async {
        guard let client, let ws = activeWorkspace else { return }
        do {
            let ch = try await client.createChannel(
                workspaceId: ws.id,
                name: name.lowercased().replacingOccurrences(of: " ", with: "-"),
                kind: isPrivate ? "private" : "public",
                topic: topic
            )
            if !channels.contains(where: { $0.id == ch.id }) {
                channels.append(ch)
            }
            await selectChannel(ch.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func listReplies(rootId: String) async -> [Message] {
        guard let client, let channelId = activeChannelId else { return [] }
        return (try? await client.listMessages(channelId: channelId, threadRootId: rootId)) ?? []
    }

    func sendReply(rootId: String, body: String) async -> Message? {
        guard let client, let channelId = activeChannelId else { return nil }
        return try? await client.postMessage(channelId: channelId, body: body, threadRootId: rootId)
    }

    func search(query: String) async -> [SearchHit] {
        guard let client, let ws = activeWorkspace else { return [] }
        return (try? await client.search(workspaceId: ws.id, query: query)) ?? []
    }

    func startOrJoinJam(title: String = "") async {
        guard let client, let ch = activeChannel else { return }
        do {
            let res = try await client.startOrJoinJam(channelId: ch.id, title: title.isEmpty ? "\(ch.name) Jam" : title)
            joinedJam = res
            activeJamByChannel[ch.id] = res.jam
            jamTranscripts = (try? await client.listJamTranscripts(jamId: res.jam.id)) ?? []
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func endJoinedJam() async {
        guard let client, let jam = joinedJam?.jam else { return }
        _ = try? await client.endJam(jamId: jam.id)
        activeJamByChannel.removeValue(forKey: jam.channelId)
        joinedJam = nil
    }

    func signOut() async {
        await socket?.disconnect()
        socket = nil
        KeychainStore.delete()
        storedSession = nil
        client = nil
        isSignedIn = false
        me = nil
        workspaces = []
        activeWorkspace = nil
        actors = []
        channels = []
        activeChannelId = nil
        messagesByChannel = [:]
        reactionsByMessage = [:]
        joinedJam = nil
    }

    func registerAPNsToken(_ hexToken: String) async {
        guard let client, isSignedIn else { return }
        _ = try? await client.registerPushDevice(platform: "apns", deviceToken: hexToken, blindWake: true)
    }

    private func requestPushNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, _ in
            if granted {
                DispatchQueue.main.async {
                    UIApplication.shared.registerForRemoteNotifications()
                }
            }
        }
    }

    private func connectSocket(workspaceId: String, channelIds: [String]) async {
        await socket?.disconnect()
        guard let client else { return }
        let sock = AwenSocket(baseURL: client.baseURL, token: client.token, workspaceId: workspaceId)
        socket = sock
        await sock.connect(
            onStatus: { [weak self] status in
                Task { @MainActor in self?.wsStatus = status }
            },
            onFrame: { [weak self] frame in
                Task { @MainActor in self?.handleFrame(frame) }
            }
        )
        await sock.subscribe(channelIds)
    }

    private func handleFrame(_ frame: WsServerFrame) {
        if frame.op == "ephemeral", frame.type == "typing", let cid = frame.channelId, let aid = frame.actorId, aid != me?.id {
            var set = typingByChannel[cid] ?? []
            set.insert(aid)
            typingByChannel[cid] = set
            Task {
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                typingByChannel[cid]?.remove(aid)
            }
            return
        }
        guard frame.op == "event", let evt = frame.event,
              let data = evt.payloadJson.data(using: .utf8) else { return }
        let dec = JSONDecoder()

        switch evt.type {
        case "channel.created":
            if let ch = try? dec.decode(Channel.self, from: data), !channels.contains(where: { $0.id == ch.id }) {
                channels.append(ch)
                Task { await socket?.subscribe([ch.id]) }
            }
        case "channel.updated":
            if let ch = try? dec.decode(Channel.self, from: data) {
                if let arch = ch.archivedAt, arch > 0 {
                    channels.removeAll { $0.id == ch.id }
                    if activeChannelId == ch.id { activeChannelId = channels.first?.id }
                } else {
                    channels = channels.map { $0.id == ch.id ? ch : $0 }
                }
            }
        case "message.created":
            if let msg = try? dec.decode(Message.self, from: data), (msg.threadRootId ?? "").isEmpty {
                appendMessage(msg)
                if msg.channelId == activeChannelId {
                    Task { try? await client?.markRead(channelId: msg.channelId, lastReadSeq: msg.seq) }
                } else if msg.authorId != me?.id {
                    unreadByChannel[msg.channelId, default: 0] += 1
                }
            }
        case "message.updated":
            if let msg = try? dec.decode(Message.self, from: data) {
                messagesByChannel[msg.channelId] = (messagesByChannel[msg.channelId] ?? []).map { $0.id == msg.id ? msg : $0 }
            }
        case "message.deleted":
            struct Del: Decodable { let message_id, channel_id: String }
            if let d = try? dec.decode(Del.self, from: data) {
                messagesByChannel[d.channel_id]?.removeAll { $0.id == d.message_id }
            }
        case "reaction.added":
            if let rx = try? dec.decode(Reaction.self, from: data) {
                var list = reactionsByMessage[rx.messageId] ?? []
                if !list.contains(where: { $0.actorId == rx.actorId && $0.emoji == rx.emoji }) {
                    list.append(rx)
                    reactionsByMessage[rx.messageId] = list
                }
            }
        case "reaction.removed":
            if let rx = try? dec.decode(Reaction.self, from: data) {
                reactionsByMessage[rx.messageId]?.removeAll { $0.actorId == rx.actorId && $0.emoji == rx.emoji }
            }
        case "jam.started":
            if let jam = try? dec.decode(Jam.self, from: data) {
                activeJamByChannel[jam.channelId] = jam
            }
        case "jam.ended":
            if let jam = try? dec.decode(Jam.self, from: data) {
                activeJamByChannel.removeValue(forKey: jam.channelId)
                if joinedJam?.jam.id == jam.id { joinedJam = nil }
            }
        case "jam.transcript":
            if let tr = try? dec.decode(JamTranscript.self, from: data), joinedJam?.jam.id == tr.jamId {
                if !jamTranscripts.contains(where: { $0.id == tr.id }) {
                    jamTranscripts.append(tr)
                }
            }
        default:
            break
        }
    }

    private func appendMessage(_ msg: Message) {
        var list = messagesByChannel[msg.channelId] ?? []
        if !list.contains(where: { $0.id == msg.id }) {
            list.append(msg)
            messagesByChannel[msg.channelId] = list
        }
    }
}

private final class WebAuthAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow } ?? ASPresentationAnchor()
    }
}
