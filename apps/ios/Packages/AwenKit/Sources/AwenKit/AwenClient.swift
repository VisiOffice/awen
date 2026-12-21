import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum AwenAPIError: Error, LocalizedError, Sendable {
    case invalidURL
    case httpError(status: Int, message: String)
    case uploadFailed(status: Int)
    case decodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid server URL"
        case let .httpError(status, message): return "HTTP \(status): \(message)"
        case let .uploadFailed(status): return "Object storage upload failed (HTTP \(status))"
        case let .decodingFailed(msg): return "Decode error: \(msg)"
        }
    }
}

private struct ErrorEnvelope: Decodable {
    let error: String?
}

public final class AwenClient: @unchecked Sendable {
    public let baseURL: URL
    public let token: String
    public var workspaceId: String?
    private let session: URLSession
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    public init(baseURL: URL, token: String, workspaceId: String? = nil, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.token = token
        self.workspaceId = workspaceId
        self.session = session
    }

    public static func nativeLoginURL(baseURL: URL, callbackScheme: String = "awen://auth/callback") -> URL? {
        var comps = URLComponents(url: baseURL.appendingPathComponent("auth/login"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [
            URLQueryItem(name: "client", value: "native"),
            URLQueryItem(name: "redirect_uri", value: callbackScheme),
        ]
        return comps?.url
    }

    public static func messagesQueryItems(
        threadRootId: String? = nil,
        beforeSeq: Int64? = nil,
        aroundSeq: Int64? = nil,
        limit: Int = 100
    ) -> [URLQueryItem] {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let root = threadRootId, !root.isEmpty {
            query.append(URLQueryItem(name: "thread_root_id", value: root))
        }
        if let beforeSeq, beforeSeq > 0 {
            query.append(URLQueryItem(name: "before_seq", value: String(beforeSeq)))
        }
        if let aroundSeq, aroundSeq > 0 {
            query.append(URLQueryItem(name: "around_seq", value: String(aroundSeq)))
        }
        return query
    }

    public func messagesURL(
        channelId: String,
        threadRootId: String? = nil,
        beforeSeq: Int64? = nil,
        aroundSeq: Int64? = nil,
        limit: Int = 100
    ) -> URL? {
        let query = Self.messagesQueryItems(
            threadRootId: threadRootId,
            beforeSeq: beforeSeq,
            aroundSeq: aroundSeq,
            limit: limit
        )
        return buildURL(path: "/v1/channels/\(channelId)/messages", query: query)
    }

    public func searchURL(workspaceId: String, query: String, channelId: String? = nil) -> URL? {
        var items = [URLQueryItem(name: "q", value: query)]
        if let channelId, !channelId.isEmpty {
            items.append(URLQueryItem(name: "channel_id", value: channelId))
        }
        return buildURL(path: "/v1/workspaces/\(workspaceId)/search", query: items)
    }

    public func messagePermalink(workspaceSlug: String, channelName: String, messageId: String) -> String {
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encodedSlug = workspaceSlug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? workspaceSlug
        let encodedChannel = channelName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? channelName
        let encodedMsg = messageId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? messageId
        return "\(base)/\(encodedSlug)/\(encodedChannel)?msg=\(encodedMsg)"
    }

    // MARK: - Auth & Workspace

    public func exchangeNativeCode(
        code: String,
        platform: String = "ios",
        label: String = "iOS"
    ) async throws -> NativeExchangeResponse {
        struct Body: Encodable {
            let code: String
            let platform: String
            let label: String
        }
        return try await request(
            method: "POST",
            path: "/auth/native/exchange",
            body: Body(code: code, platform: platform, label: label),
            authenticated: false
        )
    }

    public func health() async throws -> HealthResponse {
        try await request(method: "GET", path: "/v1/health", authenticated: false)
    }

    public func getMe(workspaceId: String? = nil) async throws -> MeResponse {
        try await request(method: "GET", path: "/v1/me", workspaceOverride: workspaceId)
    }

    public func listWorkspaces() async throws -> [Workspace] {
        struct Resp: Decodable { let workspaces: [Workspace]? }
        let res: Resp = try await request(method: "GET", path: "/v1/workspaces")
        return res.workspaces ?? []
    }

    public func listActors(workspaceId: String) async throws -> [Actor] {
        struct Resp: Decodable { let actors: [Actor]? }
        let res: Resp = try await request(method: "GET", path: "/v1/workspaces/\(workspaceId)/actors", workspaceOverride: workspaceId)
        return res.actors ?? []
    }

    // MARK: - Presence, Status & DND

    public func getPresence(workspaceId: String) async throws -> PresenceResponse {
        try await request(
            method: "GET",
            path: "/v1/workspaces/\(workspaceId)/presence",
            workspaceOverride: workspaceId
        )
    }

    public func updateMyStatus(
        statusText: String,
        statusEmoji: String = "",
        workspaceId: String? = nil
    ) async throws -> Actor {
        struct Body: Encodable {
            let statusText: String
            let statusEmoji: String
            enum CodingKeys: String, CodingKey {
                case statusText = "status_text"
                case statusEmoji = "status_emoji"
            }
        }
        return try await request(
            method: "PATCH",
            path: "/v1/me/status",
            body: Body(statusText: statusText, statusEmoji: statusEmoji),
            workspaceOverride: workspaceId
        )
    }

    public func setDnd(
        dndUntil: Int64? = nil,
        minutes: Int? = nil,
        workspaceId: String? = nil
    ) async throws -> Actor {
        struct Body: Encodable {
            let dndUntil: Int64?
            let minutes: Int?
            enum CodingKeys: String, CodingKey {
                case dndUntil = "dnd_until"
                case minutes
            }
        }
        return try await request(
            method: "PATCH",
            path: "/v1/me/dnd",
            body: Body(dndUntil: dndUntil, minutes: minutes),
            workspaceOverride: workspaceId
        )
    }

    // MARK: - Channels & Group DMs

    public func listChannels(workspaceId: String) async throws -> [Channel] {
        struct Resp: Decodable { let channels: [Channel]? }
        let res: Resp = try await request(method: "GET", path: "/v1/workspaces/\(workspaceId)/channels", workspaceOverride: workspaceId)
        return res.channels ?? []
    }

    public func createChannel(workspaceId: String, name: String, kind: String = "public", topic: String = "") async throws -> Channel {
        struct Body: Encodable { let name, kind, topic: String }
        return try await request(
            method: "POST",
            path: "/v1/workspaces/\(workspaceId)/channels",
            body: Body(name: name, kind: kind, topic: topic),
            workspaceOverride: workspaceId
        )
    }

    public func updateChannel(channelId: String, name: String? = nil, topic: String? = nil, archived: Bool? = nil) async throws -> Channel {
        struct Body: Encodable {
            let name: String?
            let topic: String?
            let archived: Bool?
        }
        return try await request(
            method: "PATCH",
            path: "/v1/channels/\(channelId)",
            body: Body(name: name, topic: topic, archived: archived)
        )
    }

    public func createOrGetDm(workspaceId: String, participantActorIds: [String]) async throws -> Channel {
        struct Body: Encodable {
            let participantActorIds: [String]
            enum CodingKeys: String, CodingKey { case participantActorIds = "participant_actor_ids" }
        }
        return try await request(
            method: "POST",
            path: "/v1/workspaces/\(workspaceId)/dms",
            body: Body(participantActorIds: participantActorIds),
            workspaceOverride: workspaceId
        )
    }

    public func createOrGetDM(workspaceId: String, participantActorIds: [String]) async throws -> Channel {
        try await createOrGetDm(workspaceId: workspaceId, participantActorIds: participantActorIds)
    }

    // MARK: - Channel Details (Pins, Members, Shared Files)

    public func listChannelPins(channelId: String) async throws -> [ChannelPin] {
        struct Resp: Decodable { let pins: [ChannelPin]? }
        let res: Resp = try await request(method: "GET", path: "/v1/channels/\(channelId)/pins")
        return res.pins ?? []
    }

    public func pinMessage(channelId: String, messageId: String) async throws -> ChannelPin {
        struct Empty: Encodable {}
        return try await request(
            method: "POST",
            path: "/v1/channels/\(channelId)/pins/\(messageId)",
            body: Empty()
        )
    }

    public func unpinMessage(channelId: String, messageId: String) async throws {
        struct Ignored: Decodable {}
        let _: Ignored = try await request(method: "DELETE", path: "/v1/channels/\(channelId)/pins/\(messageId)")
    }

    public func listChannelMembers(channelId: String) async throws -> [ChannelMemberInfo] {
        struct Resp: Decodable { let members: [ChannelMemberInfo]? }
        let res: Resp = try await request(method: "GET", path: "/v1/channels/\(channelId)/members")
        return res.members ?? []
    }

    public func addChannelMember(channelId: String, actorId: String, role: String = "member") async throws {
        struct Body: Encodable {
            let actorId: String
            let role: String
            enum CodingKeys: String, CodingKey {
                case actorId = "actor_id"
                case role
            }
        }
        struct Ignored: Decodable {}
        let _: Ignored = try await request(
            method: "POST",
            path: "/v1/channels/\(channelId)/members",
            body: Body(actorId: actorId, role: role)
        )
    }

    public func removeChannelMember(channelId: String, actorId: String) async throws {
        struct Ignored: Decodable {}
        let _: Ignored = try await request(method: "DELETE", path: "/v1/channels/\(channelId)/members/\(actorId)")
    }

    public func listChannelFiles(channelId: String) async throws -> [Attachment] {
        struct Resp: Decodable { let files: [Attachment]? }
        let res: Resp = try await request(method: "GET", path: "/v1/channels/\(channelId)/files")
        return res.files ?? []
    }

    // MARK: - Starred Channels

    public func listStars(workspaceId: String? = nil) async throws -> [String] {
        struct Resp: Decodable {
            let channelIds: [String]?
            enum CodingKeys: String, CodingKey {
                case channelIds = "channel_ids"
            }
        }
        let res: Resp = try await request(method: "GET", path: "/v1/me/stars", workspaceOverride: workspaceId)
        return res.channelIds ?? []
    }

    public func starChannel(channelId: String, workspaceId: String? = nil) async throws -> StarChannelResponse {
        struct Empty: Encodable {}
        return try await request(
            method: "POST",
            path: "/v1/me/stars/\(channelId)",
            body: Empty(),
            workspaceOverride: workspaceId
        )
    }

    public func unstarChannel(channelId: String, workspaceId: String? = nil) async throws -> StarChannelResponse {
        try await request(
            method: "DELETE",
            path: "/v1/me/stars/\(channelId)",
            workspaceOverride: workspaceId
        )
    }

    // MARK: - Messages, Scrollback, Threads, Unfurls

    public func listMessages(
        channelId: String,
        threadRootId: String? = nil,
        beforeSeq: Int64? = nil,
        aroundSeq: Int64? = nil,
        limit: Int = 100
    ) async throws -> MessageListResponse {
        let query = Self.messagesQueryItems(
            threadRootId: threadRootId,
            beforeSeq: beforeSeq,
            aroundSeq: aroundSeq,
            limit: limit
        )
        return try await request(method: "GET", path: "/v1/channels/\(channelId)/messages", query: query)
    }

    public func postMessage(
        channelId: String,
        body: String,
        threadRootId: String = "",
        alsoSendToChannel: Bool = false,
        internalNote: Bool = false,
        attachmentIds: [String] = []
    ) async throws -> Message {
        struct Body: Encodable {
            let body: String
            let threadRootId: String
            let alsoSendToChannel: Bool
            let internalNote: Bool?
            let clientNonce: String
            let attachmentIds: [String]
            enum CodingKeys: String, CodingKey {
                case body
                case threadRootId = "thread_root_id"
                case alsoSendToChannel = "also_send_to_channel"
                case internalNote = "internal"
                case clientNonce = "client_nonce"
                case attachmentIds = "attachment_ids"
            }
        }
        let nonce = "ios_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(8))"
        return try await request(
            method: "POST",
            path: "/v1/channels/\(channelId)/messages",
            body: Body(
                body: body,
                threadRootId: threadRootId,
                alsoSendToChannel: internalNote ? false : alsoSendToChannel,
                internalNote: internalNote ? true : nil,
                clientNonce: nonce,
                attachmentIds: attachmentIds
            )
        )
    }

    public func editMessage(messageId: String, body: String) async throws -> Message {
        struct Body: Encodable { let body: String }
        return try await request(method: "PATCH", path: "/v1/messages/\(messageId)", body: Body(body: body))
    }

    public func deleteMessage(messageId: String) async throws {
        struct Ignored: Decodable {}
        let _: Ignored = try await request(method: "DELETE", path: "/v1/messages/\(messageId)")
    }

    public func dismissUnfurls(messageId: String) async throws {
        struct Ignored: Decodable {}
        let _: Ignored = try await request(method: "DELETE", path: "/v1/messages/\(messageId)/unfurls")
    }

    public func addReaction(messageId: String, emoji: String) async throws -> Reaction {
        struct Body: Encodable { let emoji: String }
        return try await request(method: "POST", path: "/v1/messages/\(messageId)/reactions", body: Body(emoji: emoji))
    }

    public func removeReaction(messageId: String, emoji: String) async throws {
        struct Ignored: Decodable {}
        let encoded = emoji.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? emoji
        let _: Ignored = try await request(method: "DELETE", path: "/v1/messages/\(messageId)/reactions/\(encoded)")
    }

    public func markRead(channelId: String, lastReadSeq: Int64) async throws {
        struct Body: Encodable {
            let lastReadSeq: Int64
            let manualUnread: Bool
            enum CodingKeys: String, CodingKey {
                case lastReadSeq = "last_read_seq"
                case manualUnread = "manual_unread"
            }
        }
        struct Ignored: Decodable {}
        let _: Ignored = try await request(
            method: "POST",
            path: "/v1/channels/\(channelId)/read",
            body: Body(lastReadSeq: lastReadSeq, manualUnread: false)
        )
    }

    public func sendTyping(channelId: String, threadRootId: String? = nil, label: String? = nil) async throws {
        struct Body: Encodable {
            let threadRootId: String?
            let label: String?
            enum CodingKeys: String, CodingKey {
                case threadRootId = "thread_root_id"
                case label
            }
        }
        struct Ignored: Decodable {}
        let cleanRoot = threadRootId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = Body(
            threadRootId: (cleanRoot?.isEmpty == false) ? cleanRoot : nil,
            label: (cleanLabel?.isEmpty == false) ? cleanLabel : nil
        )
        let _: Ignored = try await request(method: "POST", path: "/v1/channels/\(channelId)/typing", body: body)
    }

    // MARK: - Global Threads, Activity & Later Bookmarks

    public func listThreads(workspaceId: String, limit: Int = 30) async throws -> [ThreadSummary] {
        struct Resp: Decodable { let threads: [ThreadSummary]? }
        let res: Resp = try await request(
            method: "GET",
            path: "/v1/workspaces/\(workspaceId)/threads",
            query: [URLQueryItem(name: "limit", value: String(limit))],
            workspaceOverride: workspaceId
        )
        return res.threads ?? []
    }

    public func listActivity(workspaceId: String, limit: Int = 50) async throws -> [ActivityItem] {
        struct Resp: Decodable { let items: [ActivityItem]? }
        let res: Resp = try await request(
            method: "GET",
            path: "/v1/workspaces/\(workspaceId)/activity",
            query: [URLQueryItem(name: "limit", value: String(limit))],
            workspaceOverride: workspaceId
        )
        return res.items ?? []
    }

    public func listBookmarks(workspaceId: String? = nil) async throws -> [BookmarkItem] {
        struct Resp: Decodable { let bookmarks: [BookmarkItem]? }
        let res: Resp = try await request(method: "GET", path: "/v1/me/bookmarks", workspaceOverride: workspaceId)
        return res.bookmarks ?? []
    }

    public func addBookmark(messageId: String, workspaceId: String? = nil) async throws -> BookmarkItem {
        struct Empty: Encodable {}
        return try await request(
            method: "POST",
            path: "/v1/me/bookmarks/\(messageId)",
            body: Empty(),
            workspaceOverride: workspaceId
        )
    }

    public func removeBookmark(messageId: String, workspaceId: String? = nil) async throws {
        struct Ignored: Decodable {}
        let _: Ignored = try await request(
            method: "DELETE",
            path: "/v1/me/bookmarks/\(messageId)",
            workspaceOverride: workspaceId
        )
    }

    // MARK: - Notification Preferences

    public func getNotificationPrefs(workspaceId: String? = nil) async throws -> NotificationPrefsResponse {
        try await request(method: "GET", path: "/v1/me/notifications", workspaceOverride: workspaceId)
    }

    public func setChannelNotificationLevel(channelId: String, level: ChannelNotifLevel) async throws -> ChannelNotifPref {
        struct Body: Encodable { let level: ChannelNotifLevel }
        return try await request(
            method: "PUT",
            path: "/v1/channels/\(channelId)/notifications",
            body: Body(level: level)
        )
    }

    // MARK: - Reminders & Scheduled Messages

    public func listReminders(workspaceId: String? = nil) async throws -> [Reminder] {
        struct Resp: Decodable { let reminders: [Reminder]? }
        let res: Resp = try await request(method: "GET", path: "/v1/me/reminders", workspaceOverride: workspaceId)
        return res.reminders ?? []
    }

    public func createReminder(
        channelId: String,
        text: String,
        remindAt: Int64,
        workspaceId: String? = nil
    ) async throws -> Reminder {
        struct Body: Encodable {
            let channelId: String
            let text: String
            let remindAt: Int64
            enum CodingKeys: String, CodingKey {
                case text
                case channelId = "channel_id"
                case remindAt = "remind_at"
            }
        }
        return try await request(
            method: "POST",
            path: "/v1/me/reminders",
            body: Body(channelId: channelId, text: text, remindAt: remindAt),
            workspaceOverride: workspaceId
        )
    }

    public func deleteReminder(reminderId: String, workspaceId: String? = nil) async throws {
        struct Ignored: Decodable {}
        let _: Ignored = try await request(
            method: "DELETE",
            path: "/v1/me/reminders/\(reminderId)",
            workspaceOverride: workspaceId
        )
    }

    public func listScheduledMessages(workspaceId: String? = nil) async throws -> [ScheduledMessage] {
        struct Resp: Decodable {
            let scheduledMessages: [ScheduledMessage]?
            enum CodingKeys: String, CodingKey {
                case scheduledMessages = "scheduled_messages"
            }
        }
        let res: Resp = try await request(method: "GET", path: "/v1/me/scheduled", workspaceOverride: workspaceId)
        return res.scheduledMessages ?? []
    }

    public func scheduleMessage(
        channelId: String,
        body: String,
        sendAt: Int64,
        threadRootId: String = ""
    ) async throws -> ScheduledMessage {
        struct Body: Encodable {
            let body: String
            let sendAt: Int64
            let threadRootId: String
            enum CodingKeys: String, CodingKey {
                case body
                case sendAt = "send_at"
                case threadRootId = "thread_root_id"
            }
        }
        return try await request(
            method: "POST",
            path: "/v1/channels/\(channelId)/scheduled",
            body: Body(body: body, sendAt: sendAt, threadRootId: threadRootId)
        )
    }

    public func cancelScheduledMessage(scheduledId: String, workspaceId: String? = nil) async throws {
        struct Ignored: Decodable {}
        let _: Ignored = try await request(
            method: "DELETE",
            path: "/v1/me/scheduled/\(scheduledId)",
            workspaceOverride: workspaceId
        )
    }

    // MARK: - Custom Emoji

    public func listEmoji(workspaceId: String) async throws -> [CustomEmoji] {
        struct Resp: Decodable { let emoji: [CustomEmoji]? }
        let res: Resp = try await request(
            method: "GET",
            path: "/v1/workspaces/\(workspaceId)/emoji",
            workspaceOverride: workspaceId
        )
        return res.emoji ?? []
    }

    // MARK: - Search & Uploads

    public func search(workspaceId: String, query: String, channelId: String? = nil) async throws -> [SearchHit] {
        struct Resp: Decodable { let hits: [SearchHit]? }
        var items = [URLQueryItem(name: "q", value: query)]
        if let channelId, !channelId.isEmpty {
            items.append(URLQueryItem(name: "channel_id", value: channelId))
        }
        let res: Resp = try await request(
            method: "GET",
            path: "/v1/workspaces/\(workspaceId)/search",
            query: items,
            workspaceOverride: workspaceId
        )
        return res.hits ?? []
    }

    public func uploadFile(
        channelId: String,
        filename: String,
        mimeType: String,
        data: Data
    ) async throws -> UploadResponse {
        struct Body: Encodable {
            let filename: String
            let mimeType: String
            let byteSize: Int64
            enum CodingKeys: String, CodingKey {
                case filename
                case mimeType = "mime_type"
                case byteSize = "byte_size"
            }
        }
        let presigned: UploadResponse = try await request(
            method: "POST",
            path: "/v1/channels/\(channelId)/uploads",
            body: Body(filename: filename, mimeType: mimeType, byteSize: Int64(data.count))
        )
        guard let putURL = URL(string: presigned.uploadUrl) else {
            throw AwenAPIError.invalidURL
        }
        var putReq = URLRequest(url: putURL)
        putReq.httpMethod = "PUT"
        putReq.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        let (_, resp) = try await performUpload(putReq, from: data)
        if let http = resp as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw AwenAPIError.uploadFailed(status: http.statusCode)
        }
        return presigned
    }

    // MARK: - Jams & Push Devices

    public func getActiveJam(channelId: String) async throws -> ActiveJamResponse {
        try await request(method: "GET", path: "/v1/channels/\(channelId)/jams")
    }

    public func startOrJoinJam(channelId: String, title: String = "") async throws -> JamJoinResponse {
        struct Body: Encodable { let title: String }
        return try await request(method: "POST", path: "/v1/channels/\(channelId)/jams", body: Body(title: title))
    }

    public func endJam(jamId: String) async throws -> Jam {
        struct Empty: Encodable {}
        return try await request(method: "POST", path: "/v1/jams/\(jamId)/end", body: Empty())
    }

    public func listJamTranscripts(jamId: String) async throws -> [JamTranscript] {
        struct Resp: Decodable { let transcripts: [JamTranscript]? }
        let res: Resp = try await request(method: "GET", path: "/v1/jams/\(jamId)/transcripts")
        return res.transcripts ?? []
    }

    public func registerPushDevice(platform: String = "apns", deviceToken: String, blindWake: Bool = true) async throws -> PushDevice {
        struct Body: Encodable {
            let platform: String
            let deviceToken: String
            let blindWake: Bool
            enum CodingKeys: String, CodingKey {
                case platform
                case deviceToken = "device_token"
                case blindWake = "blind_wake"
            }
        }
        return try await request(
            method: "POST",
            path: "/v1/me/push-devices",
            body: Body(platform: platform, deviceToken: deviceToken, blindWake: blindWake)
        )
    }

    public func deletePushDevice(deviceId: String) async throws {
        struct Ignored: Decodable {}
        let _: Ignored = try await request(method: "DELETE", path: "/v1/me/push-devices/\(deviceId)")
    }

    // MARK: - Agents (Profiles, Drafts, Live Status & Automations)

    public func getAgentProfile(actorId: String, workspaceId: String? = nil) async throws -> AgentProfile {
        try await request(
            method: "GET",
            path: "/v1/agents/\(actorId)/profile",
            workspaceOverride: workspaceId
        )
    }

    public func updateAgentProfile(
        actorId: String,
        patch: AgentProfilePatch,
        workspaceId: String? = nil
    ) async throws -> AgentProfile {
        try await request(
            method: "PATCH",
            path: "/v1/agents/\(actorId)/profile",
            body: patch,
            workspaceOverride: workspaceId
        )
    }

    public func listChannelDrafts(channelId: String) async throws -> [AgentDraft] {
        struct Resp: Decodable { let drafts: [AgentDraft]? }
        let res: Resp = try await request(method: "GET", path: "/v1/channels/\(channelId)/drafts")
        return res.drafts ?? []
    }

    public func sendDraft(draftId: String, body: String? = nil) async throws -> DraftSendResponse {
        struct SendBody: Encodable {
            let body: String?
        }
        return try await request(
            method: "POST",
            path: "/v1/drafts/\(draftId)/send",
            body: SendBody(body: body)
        )
    }

    public func discardDraft(draftId: String) async throws -> AgentDraft {
        struct Empty: Encodable {}
        return try await request(
            method: "POST",
            path: "/v1/drafts/\(draftId)/discard",
            body: Empty()
        )
    }

    public func listChannelSuggestions(channelId: String) async throws -> [AgentSuggestion] {
        struct Resp: Decodable { let suggestions: [AgentSuggestion]? }
        let res: Resp = try await request(method: "GET", path: "/v1/channels/\(channelId)/suggestions")
        return res.suggestions ?? []
    }

    public func acceptSuggestion(suggestionId: String) async throws -> SuggestionAcceptResponse {
        struct Empty: Encodable {}
        return try await request(
            method: "POST",
            path: "/v1/suggestions/\(suggestionId)/accept",
            body: Empty()
        )
    }

    public func dismissSuggestion(suggestionId: String) async throws -> AgentSuggestion {
        struct Empty: Encodable {}
        return try await request(
            method: "POST",
            path: "/v1/suggestions/\(suggestionId)/dismiss",
            body: Empty()
        )
    }

    public func listAgentAutonomy(actorId: String, workspaceId: String? = nil) async throws -> AgentAutonomyListResponse {
        try await request(
            method: "GET",
            path: "/v1/agents/\(actorId)/autonomy",
            workspaceOverride: workspaceId
        )
    }

    public func getAgentChannelAutonomy(
        actorId: String,
        channelId: String,
        workspaceId: String? = nil
    ) async throws -> ChannelAutonomyResponse {
        try await request(
            method: "GET",
            path: "/v1/agents/\(actorId)/channels/\(channelId)/autonomy",
            workspaceOverride: workspaceId
        )
    }

    public func setAgentChannelAutonomy(
        actorId: String,
        channelId: String,
        autonomy: String?,
        workspaceId: String? = nil
    ) async throws -> ChannelAutonomyResponse {
        struct Body: Encodable {
            let autonomy: String?
            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                if let autonomy {
                    try container.encode(autonomy, forKey: .autonomy)
                } else {
                    try container.encodeNil(forKey: .autonomy)
                }
            }
            enum CodingKeys: String, CodingKey { case autonomy }
        }
        return try await request(
            method: "PUT",
            path: "/v1/agents/\(actorId)/channels/\(channelId)/autonomy",
            body: Body(autonomy: autonomy),
            workspaceOverride: workspaceId
        )
    }

    public func clearAgentChannelAutonomy(
        actorId: String,
        channelId: String,
        workspaceId: String? = nil
    ) async throws -> ChannelAutonomyResponse {
        try await request(
            method: "DELETE",
            path: "/v1/agents/\(actorId)/channels/\(channelId)/autonomy",
            workspaceOverride: workspaceId
        )
    }

    public func listChannelAgentStatuses(channelId: String) async throws -> [AgentStatus] {
        struct Resp: Decodable { let statuses: [AgentStatus]? }
        let res: Resp = try await request(method: "GET", path: "/v1/channels/\(channelId)/agent-statuses")
        return res.statuses ?? []
    }

    public func automationsURL(workspaceId: String, agentActorId: String? = nil) -> URL? {
        var query: [URLQueryItem] = []
        if let agentActorId, !agentActorId.isEmpty {
            query.append(URLQueryItem(name: "agent_actor_id", value: agentActorId))
        }
        return buildURL(path: "/v1/workspaces/\(workspaceId)/automations", query: query)
    }

    public func listAutomations(workspaceId: String, agentActorId: String? = nil) async throws -> [AgentAutomation] {
        struct Resp: Decodable { let automations: [AgentAutomation]? }
        var query: [URLQueryItem] = []
        if let agentActorId, !agentActorId.isEmpty {
            query.append(URLQueryItem(name: "agent_actor_id", value: agentActorId))
        }
        let res: Resp = try await request(
            method: "GET",
            path: "/v1/workspaces/\(workspaceId)/automations",
            query: query,
            workspaceOverride: workspaceId
        )
        return res.automations ?? []
    }

    public func getAutomation(automationId: String) async throws -> AgentAutomation {
        try await request(method: "GET", path: "/v1/automations/\(automationId)")
    }

    public func createAutomation(
        workspaceId: String,
        payload: AgentAutomationCreate
    ) async throws -> AgentAutomation {
        try await request(
            method: "POST",
            path: "/v1/workspaces/\(workspaceId)/automations",
            body: payload,
            workspaceOverride: workspaceId
        )
    }

    public func updateAutomation(
        automationId: String,
        patch: AgentAutomationPatch
    ) async throws -> AgentAutomation {
        try await request(
            method: "PATCH",
            path: "/v1/automations/\(automationId)",
            body: patch
        )
    }

    public func deleteAutomation(automationId: String) async throws {
        struct Ignored: Decodable {}
        let _: Ignored = try await request(method: "DELETE", path: "/v1/automations/\(automationId)")
    }

    public func runAutomationNow(automationId: String) async throws -> AutomationRunResponse {
        struct Empty: Encodable {}
        return try await request(
            method: "POST",
            path: "/v1/automations/\(automationId)/run",
            body: Empty()
        )
    }

    // MARK: - Core Request Helper

    private func buildURL(path: String, query: [URLQueryItem]) -> URL? {
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        var comps = URLComponents(url: baseURL.appendingPathComponent(trimmed), resolvingAgainstBaseURL: false)
        if !query.isEmpty {
            comps?.queryItems = query
        }
        return comps?.url
    }

    private func request<T: Decodable>(
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        workspaceOverride: String? = nil,
        authenticated: Bool = true
    ) async throws -> T {
        let req = try buildRequest(method: method, path: path, query: query, bodyData: nil, workspaceOverride: workspaceOverride, authenticated: authenticated)
        return try await execute(req)
    }

    private func request<T: Decodable, B: Encodable>(
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        body: B,
        workspaceOverride: String? = nil,
        authenticated: Bool = true
    ) async throws -> T {
        let data = try encoder.encode(body)
        let req = try buildRequest(method: method, path: path, query: query, bodyData: data, workspaceOverride: workspaceOverride, authenticated: authenticated)
        return try await execute(req)
    }

    private func buildRequest(
        method: String,
        path: String,
        query: [URLQueryItem],
        bodyData: Data?,
        workspaceOverride: String?,
        authenticated: Bool
    ) throws -> URLRequest {
        guard let url = buildURL(path: path, query: query) else { throw AwenAPIError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if authenticated && !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let ws = workspaceOverride ?? workspaceId, !ws.isEmpty {
            req.setValue(ws, forHTTPHeaderField: "X-Awen-Workspace")
        }
        if let bodyData {
            req.httpBody = bodyData
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func performData(_ req: URLRequest) async throws -> (Data, URLResponse) {
        try await withCheckedThrowingContinuation { cont in
            let task = session.dataTask(with: req) { data, resp, err in
                if let err {
                    cont.resume(throwing: err)
                } else if let resp {
                    cont.resume(returning: (data ?? Data(), resp))
                } else {
                    cont.resume(throwing: AwenAPIError.httpError(status: 0, message: "No HTTP response"))
                }
            }
            task.resume()
        }
    }

    private func performUpload(_ req: URLRequest, from bodyData: Data) async throws -> (Data, URLResponse) {
        try await withCheckedThrowingContinuation { cont in
            let task = session.uploadTask(with: req, from: bodyData) { data, resp, err in
                if let err {
                    cont.resume(throwing: err)
                } else if let resp {
                    cont.resume(returning: (data ?? Data(), resp))
                } else {
                    cont.resume(throwing: AwenAPIError.httpError(status: 0, message: "No HTTP response"))
                }
            }
            task.resume()
        }
    }

    private func execute<T: Decodable>(_ req: URLRequest) async throws -> T {
        let (data, resp) = try await performData(req)
        guard let http = resp as? HTTPURLResponse else {
            throw AwenAPIError.httpError(status: 0, message: "No HTTP response")
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            let env = try? decoder.decode(ErrorEnvelope.self, from: data)
            let msg = env?.error ?? String(data: data, encoding: .utf8) ?? "Request failed"
            throw AwenAPIError.httpError(status: http.statusCode, message: msg)
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw AwenAPIError.decodingFailed(error.localizedDescription)
        }
    }
}
