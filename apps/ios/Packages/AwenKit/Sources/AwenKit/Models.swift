import Foundation

public struct Workspace: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let slug: String
    public let name: String
    public let externalOrgId: String?
    public let role: String?
    public let storageLimitBytes: Int64?
    public let sessionMaxAge: Int64?
    public let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case id, slug, name, role
        case externalOrgId = "external_org_id"
        case storageLimitBytes = "storage_limit_bytes"
        case sessionMaxAge = "session_max_age"
        case createdAt = "created_at"
    }
}

public struct AwenUser: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let issuer: String?
    public let subject: String?
    public let email: String?
    public let displayName: String?
    public let entitlementPlan: String?

    enum CodingKeys: String, CodingKey {
        case id, issuer, subject, email
        case displayName = "display_name"
        case entitlementPlan = "entitlement_plan"
    }
}

public struct Actor: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let workspaceId: String
    public let userId: String?
    public let kind: String // "human" | "agent"
    public let handle: String
    public let displayName: String
    public let avatarUrl: String?
    public let ownerActorId: String?
    public let status: String // "active" | "revoked"
    public let statusText: String?
    public let statusEmoji: String?
    public let dndUntil: Int64?
    public let createdAt: Int64

    public init(
        id: String,
        workspaceId: String,
        userId: String? = nil,
        kind: String,
        handle: String,
        displayName: String,
        avatarUrl: String? = nil,
        ownerActorId: String? = nil,
        status: String,
        statusText: String? = nil,
        statusEmoji: String? = nil,
        dndUntil: Int64? = nil,
        createdAt: Int64
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.userId = userId
        self.kind = kind
        self.handle = handle
        self.displayName = displayName
        self.avatarUrl = avatarUrl
        self.ownerActorId = ownerActorId
        self.status = status
        self.statusText = statusText
        self.statusEmoji = statusEmoji
        self.dndUntil = dndUntil
        self.createdAt = createdAt
    }

    public var isAgent: Bool { kind == "agent" }
    public var isRevoked: Bool { status == "revoked" }

    public var formattedStatus: String {
        let emoji = statusEmoji?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text = statusText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch (emoji.isEmpty, text.isEmpty) {
        case (true, true): return ""
        case (false, true): return emoji
        case (true, false): return text
        case (false, false): return "\(emoji) \(text)"
        }
    }

    public func isDndActive(nowUnix: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
        guard let dndUntil else { return false }
        return dndUntil > nowUnix
    }

    public func updatingStatus(text: String?, emoji: String?) -> Actor {
        Actor(
            id: id,
            workspaceId: workspaceId,
            userId: userId,
            kind: kind,
            handle: handle,
            displayName: displayName,
            avatarUrl: avatarUrl,
            ownerActorId: ownerActorId,
            status: status,
            statusText: text,
            statusEmoji: emoji,
            dndUntil: dndUntil,
            createdAt: createdAt
        )
    }

    public func updatingDnd(until: Int64) -> Actor {
        Actor(
            id: id,
            workspaceId: workspaceId,
            userId: userId,
            kind: kind,
            handle: handle,
            displayName: displayName,
            avatarUrl: avatarUrl,
            ownerActorId: ownerActorId,
            status: status,
            statusText: statusText,
            statusEmoji: statusEmoji,
            dndUntil: until,
            createdAt: createdAt
        )
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, handle, status
        case workspaceId = "workspace_id"
        case userId = "user_id"
        case displayName = "display_name"
        case avatarUrl = "avatar_url"
        case ownerActorId = "owner_actor_id"
        case statusText = "status_text"
        case statusEmoji = "status_emoji"
        case dndUntil = "dnd_until"
        case createdAt = "created_at"
    }
}

public enum ChannelNotifLevel: String, Codable, Sendable, Hashable, CaseIterable {
    case all
    case mentions
    case muted

    public var displayName: String {
        switch self {
        case .all: return "All Messages"
        case .mentions: return "Mentions Only"
        case .muted: return "Muted"
        }
    }
}

public struct ChannelNotifPref: Codable, Identifiable, Hashable, Sendable {
    public let channelId: String
    public let level: ChannelNotifLevel
    public let updatedAt: Int64

    public var id: String { channelId }

    public init(channelId: String, level: ChannelNotifLevel, updatedAt: Int64) {
        self.channelId = channelId
        self.level = level
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case level
        case channelId = "channel_id"
        case updatedAt = "updated_at"
    }
}

public struct NotificationPrefsResponse: Codable, Hashable, Sendable {
    public let dndUntil: Int64
    public let channels: [ChannelNotifPref]

    public init(dndUntil: Int64, channels: [ChannelNotifPref]) {
        self.dndUntil = dndUntil
        self.channels = channels
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.dndUntil = try container.decodeIfPresent(Int64.self, forKey: .dndUntil) ?? 0
        self.channels = try container.decodeIfPresent([ChannelNotifPref].self, forKey: .channels) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case channels
        case dndUntil = "dnd_until"
    }
}

public struct Channel: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let workspaceId: String
    public let kind: String // "public" | "private" | "dm" | "group_dm"
    public let name: String
    public let topic: String
    public let dmKey: String?
    public let unreadCount: Int?
    public let lastMessageSeq: Int64?
    public let createdBy: String
    public let archivedAt: Int64?
    public let createdAt: Int64

    public var isDM: Bool { kind == "dm" || kind == "group_dm" }
    public var isGroupDM: Bool { kind == "group_dm" }
    public var isPrivate: Bool { kind == "private" }

    public func dmPeerIds(excluding actorId: String?) -> [String] {
        guard let dmKey, dmKey.hasPrefix("dm:") else { return [] }
        let all = dmKey.dropFirst(3).split(separator: ",").map(String.init).filter { !$0.isEmpty }
        guard let actorId else { return all }
        let peers = all.filter { $0 != actorId }
        return peers.isEmpty ? all : peers
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, name, topic
        case workspaceId = "workspace_id"
        case dmKey = "dm_key"
        case unreadCount = "unread_count"
        case lastMessageSeq = "last_message_seq"
        case createdBy = "created_by"
        case archivedAt = "archived_at"
        case createdAt = "created_at"
    }
}

public struct Attachment: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let workspaceId: String
    public let channelId: String
    public let messageId: String?
    public let uploaderId: String
    public let objectKey: String
    public let filename: String
    public let mimeType: String
    public let byteSize: Int64
    public let width: Int?
    public let height: Int?
    public let downloadUrl: String?
    public let createdAt: Int64

    public var isImage: Bool { mimeType.hasPrefix("image/") }

    enum CodingKeys: String, CodingKey {
        case id, filename, width, height
        case workspaceId = "workspace_id"
        case channelId = "channel_id"
        case messageId = "message_id"
        case uploaderId = "uploader_id"
        case objectKey = "object_key"
        case mimeType = "mime_type"
        case byteSize = "byte_size"
        case downloadUrl = "download_url"
        case createdAt = "created_at"
    }
}

public struct LinkUnfurl: Codable, Identifiable, Hashable, Sendable {
    public let url: String
    public let title: String?
    public let description: String?
    public let siteName: String?
    public let imageUrl: String?

    public var id: String { url }

    public init(
        url: String,
        title: String? = nil,
        description: String? = nil,
        siteName: String? = nil,
        imageUrl: String? = nil
    ) {
        self.url = url
        self.title = title
        self.description = description
        self.siteName = siteName
        self.imageUrl = imageUrl
    }

    enum CodingKeys: String, CodingKey {
        case url, title, description
        case siteName = "site_name"
        case imageUrl = "image_url"
    }
}

public struct Reaction: Codable, Hashable, Sendable {
    public let messageId: String
    public let actorId: String
    public let emoji: String
    public let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case emoji
        case messageId = "message_id"
        case actorId = "actor_id"
        case createdAt = "created_at"
    }
}

public struct ExternalThread: Codable, Hashable, Sendable {
    public let app: String
    public let channel: String
    public let label: String
    public let state: String // "waiting" | "active" | "resolved"
    public let url: String?

    public init(app: String, channel: String, label: String, state: String, url: String? = nil) {
        self.app = app
        self.channel = channel
        self.label = label
        self.state = state
        self.url = url
    }

    public var safeURL: URL? {
        guard let raw = url?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return nil }
        return URL(string: raw)
    }

    public var stateDisplayLabel: String {
        switch state {
        case "waiting": return "Waiting"
        case "active": return "Active"
        case "resolved": return "Resolved"
        default: return state.capitalized
        }
    }
}

public struct Message: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let seq: Int64
    public let workspaceId: String
    public let channelId: String
    public let threadRootId: String?
    public let alsoSendToChannel: Bool?
    public let authorId: String
    public let body: String
    public let clientNonce: String?
    public let replyCount: Int
    public let lastReplyAt: Int64?
    public let threadParticipantIds: [String]?
    public let editedAt: Int64?
    public let deletedAt: Int64?
    public let attachments: [Attachment]?
    public let reactions: [Reaction]?
    public let unfurls: [LinkUnfurl]?
    public let approval: MessageApproval?
    public let proactive: Bool?
    public let externalThread: ExternalThread?
    public let internalNote: Bool?
    public let createdAt: Int64

    public init(
        id: String,
        seq: Int64,
        workspaceId: String,
        channelId: String,
        threadRootId: String? = nil,
        alsoSendToChannel: Bool? = nil,
        authorId: String,
        body: String,
        clientNonce: String? = nil,
        replyCount: Int = 0,
        lastReplyAt: Int64? = nil,
        threadParticipantIds: [String]? = nil,
        editedAt: Int64? = nil,
        deletedAt: Int64? = nil,
        attachments: [Attachment]? = nil,
        reactions: [Reaction]? = nil,
        unfurls: [LinkUnfurl]? = nil,
        approval: MessageApproval? = nil,
        proactive: Bool? = nil,
        externalThread: ExternalThread? = nil,
        internalNote: Bool? = nil,
        createdAt: Int64
    ) {
        self.id = id
        self.seq = seq
        self.workspaceId = workspaceId
        self.channelId = channelId
        self.threadRootId = threadRootId
        self.alsoSendToChannel = alsoSendToChannel
        self.authorId = authorId
        self.body = body
        self.clientNonce = clientNonce
        self.replyCount = replyCount
        self.lastReplyAt = lastReplyAt
        self.threadParticipantIds = threadParticipantIds
        self.editedAt = editedAt
        self.deletedAt = deletedAt
        self.attachments = attachments
        self.reactions = reactions
        self.unfurls = unfurls
        self.approval = approval
        self.proactive = proactive
        self.externalThread = externalThread
        self.internalNote = internalNote
        self.createdAt = createdAt
    }

    public func updatingUnfurls(_ nextUnfurls: [LinkUnfurl]) -> Message {
        Message(
            id: id,
            seq: seq,
            workspaceId: workspaceId,
            channelId: channelId,
            threadRootId: threadRootId,
            alsoSendToChannel: alsoSendToChannel,
            authorId: authorId,
            body: body,
            clientNonce: clientNonce,
            replyCount: replyCount,
            lastReplyAt: lastReplyAt,
            threadParticipantIds: threadParticipantIds,
            editedAt: editedAt,
            deletedAt: deletedAt,
            attachments: attachments,
            reactions: reactions,
            unfurls: nextUnfurls,
            approval: approval,
            proactive: proactive,
            externalThread: externalThread,
            internalNote: internalNote,
            createdAt: createdAt
        )
    }

    public func updatingThreadMeta(
        replyCount: Int,
        lastReplyAt: Int64?,
        threadParticipantIds: [String]?
    ) -> Message {
        Message(
            id: id,
            seq: seq,
            workspaceId: workspaceId,
            channelId: channelId,
            threadRootId: threadRootId,
            alsoSendToChannel: alsoSendToChannel,
            authorId: authorId,
            body: body,
            clientNonce: clientNonce,
            replyCount: replyCount,
            lastReplyAt: lastReplyAt,
            threadParticipantIds: threadParticipantIds,
            editedAt: editedAt,
            deletedAt: deletedAt,
            attachments: attachments,
            reactions: reactions,
            unfurls: unfurls,
            approval: approval,
            proactive: proactive,
            externalThread: externalThread,
            internalNote: internalNote,
            createdAt: createdAt
        )
    }

    enum CodingKeys: String, CodingKey {
        case id, seq, body, attachments, reactions, unfurls, approval, proactive
        case workspaceId = "workspace_id"
        case channelId = "channel_id"
        case threadRootId = "thread_root_id"
        case alsoSendToChannel = "also_send_to_channel"
        case authorId = "author_id"
        case clientNonce = "client_nonce"
        case replyCount = "reply_count"
        case lastReplyAt = "last_reply_at"
        case threadParticipantIds = "thread_participant_ids"
        case editedAt = "edited_at"
        case deletedAt = "deleted_at"
        case externalThread = "external_thread"
        case internalNote = "internal"
        case createdAt = "created_at"
    }
}

public struct MessageListResponse: Codable, Hashable, Sendable {
    public let messages: [Message]
    public let hasMore: Bool

    public init(messages: [Message], hasMore: Bool) {
        self.messages = messages
        self.hasMore = hasMore
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.messages = try container.decodeIfPresent([Message].self, forKey: .messages) ?? []
        self.hasMore = try container.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
    }

    enum CodingKeys: String, CodingKey {
        case messages
        case hasMore = "has_more"
    }
}

public struct ChannelPin: Codable, Identifiable, Hashable, Sendable {
    public let workspaceId: String
    public let channelId: String
    public let messageId: String
    public let pinnedBy: String
    public let pinnedAt: Int64
    public let message: Message

    public var id: String { messageId }

    public func updatingMessageUnfurls(_ unfurls: [LinkUnfurl]) -> ChannelPin {
        ChannelPin(
            workspaceId: workspaceId,
            channelId: channelId,
            messageId: messageId,
            pinnedBy: pinnedBy,
            pinnedAt: pinnedAt,
            message: message.updatingUnfurls(unfurls)
        )
    }

    enum CodingKeys: String, CodingKey {
        case message
        case workspaceId = "workspace_id"
        case channelId = "channel_id"
        case messageId = "message_id"
        case pinnedBy = "pinned_by"
        case pinnedAt = "pinned_at"
    }
}

public struct ChannelMemberInfo: Codable, Identifiable, Hashable, Sendable {
    public let actor: Actor
    public let role: String
    public let joinedAt: Int64

    public var id: String { actor.id }

    enum CodingKeys: String, CodingKey {
        case actor, role
        case joinedAt = "joined_at"
    }
}

public struct ThreadSummary: Codable, Identifiable, Hashable, Sendable {
    public let root: Message
    public let channelId: String
    public let channelName: String
    public let channelKind: String
    public let recentReplies: [Message]
    public let unread: Bool

    public var id: String { root.id }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.root = try container.decode(Message.self, forKey: .root)
        self.channelId = try container.decode(String.self, forKey: .channelId)
        self.channelName = try container.decode(String.self, forKey: .channelName)
        self.channelKind = try container.decode(String.self, forKey: .channelKind)
        self.recentReplies = try container.decodeIfPresent([Message].self, forKey: .recentReplies) ?? []
        self.unread = try container.decodeIfPresent(Bool.self, forKey: .unread) ?? false
    }

    enum CodingKeys: String, CodingKey {
        case root, unread
        case channelId = "channel_id"
        case channelName = "channel_name"
        case channelKind = "channel_kind"
        case recentReplies = "recent_replies"
    }
}

public struct ActivityItem: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let kind: String // "mention" | "reaction"
    public let channelId: String
    public let channelName: String
    public let channelKind: String
    public let actorId: String
    public let emoji: String?
    public let message: Message
    public let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case id, kind, emoji, message
        case channelId = "channel_id"
        case channelName = "channel_name"
        case channelKind = "channel_kind"
        case actorId = "actor_id"
        case createdAt = "created_at"
    }
}

public struct BookmarkItem: Codable, Identifiable, Hashable, Sendable {
    public let messageId: String
    public let channelId: String
    public let channelName: String
    public let channelKind: String
    public let createdAt: Int64
    public let message: Message

    public var id: String { messageId }

    enum CodingKeys: String, CodingKey {
        case message
        case messageId = "message_id"
        case channelId = "channel_id"
        case channelName = "channel_name"
        case channelKind = "channel_kind"
        case createdAt = "created_at"
    }
}

public struct Reminder: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let workspaceId: String
    public let channelId: String
    public let actorId: String
    public let text: String
    public let remindAt: Int64
    public let deliveredAt: Int64?
    public let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case id, text
        case workspaceId = "workspace_id"
        case channelId = "channel_id"
        case actorId = "actor_id"
        case remindAt = "remind_at"
        case deliveredAt = "delivered_at"
        case createdAt = "created_at"
    }
}

public struct ScheduledMessage: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let workspaceId: String
    public let channelId: String
    public let threadRootId: String?
    public let authorId: String
    public let body: String
    public let sendAt: Int64
    public let sentAt: Int64?
    public let canceledAt: Int64?
    public let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case id, body
        case workspaceId = "workspace_id"
        case channelId = "channel_id"
        case threadRootId = "thread_root_id"
        case authorId = "author_id"
        case sendAt = "send_at"
        case sentAt = "sent_at"
        case canceledAt = "canceled_at"
        case createdAt = "created_at"
    }
}

public struct CustomEmoji: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let workspaceId: String
    public let shortcode: String
    public let objectKey: String?
    public let imageUrl: String
    public let createdBy: String
    public let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case id, shortcode
        case workspaceId = "workspace_id"
        case objectKey = "object_key"
        case imageUrl = "image_url"
        case createdBy = "created_by"
        case createdAt = "created_at"
    }
}

public struct PresenceResponse: Codable, Hashable, Sendable {
    public let onlineActorIds: [String]
    public let pausedAgentIds: [String]

    public init(onlineActorIds: [String], pausedAgentIds: [String] = []) {
        self.onlineActorIds = onlineActorIds
        self.pausedAgentIds = pausedAgentIds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.onlineActorIds = try container.decodeIfPresent([String].self, forKey: .onlineActorIds) ?? []
        self.pausedAgentIds = try container.decodeIfPresent([String].self, forKey: .pausedAgentIds) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case onlineActorIds = "online_actor_ids"
        case pausedAgentIds = "paused_agent_ids"
    }
}

public struct StarChannelResponse: Codable, Hashable, Sendable {
    public let channelId: String
    public let starred: Bool

    enum CodingKeys: String, CodingKey {
        case starred
        case channelId = "channel_id"
    }
}

public struct Jam: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let workspaceId: String
    public let channelId: String
    public let title: String
    public let livekitRoom: String
    public let startedBy: String
    public let startedAt: Int64
    public let endedAt: Int64?

    enum CodingKeys: String, CodingKey {
        case id, title
        case workspaceId = "workspace_id"
        case channelId = "channel_id"
        case livekitRoom = "livekit_room"
        case startedBy = "started_by"
        case startedAt = "started_at"
        case endedAt = "ended_at"
    }
}

public struct JamTranscript: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let jamId: String
    public let channelId: String
    public let speakerActorId: String?
    public let speakerLabel: String
    public let text: String
    public let startMs: Int64
    public let endMs: Int64
    public let isFinal: Bool
    public let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case id, text
        case jamId = "jam_id"
        case channelId = "channel_id"
        case speakerActorId = "speaker_actor_id"
        case speakerLabel = "speaker_label"
        case startMs = "start_ms"
        case endMs = "end_ms"
        case isFinal = "is_final"
        case createdAt = "created_at"
    }
}

public struct AwenEvent: Codable, Identifiable, Sendable {
    public let seq: Int64
    public let id: String
    public let workspaceId: String
    public let channelId: String?
    public let actorId: String
    public let type: String
    public let payloadJson: String
    public let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case seq, id, type
        case workspaceId = "workspace_id"
        case channelId = "channel_id"
        case actorId = "actor_id"
        case payloadJson = "payload_json"
        case createdAt = "created_at"
    }
}

public struct SearchHit: Codable, Identifiable, Hashable, Sendable {
    public let source: String // "message" | "jam_transcript"
    public let id: String
    public let channelId: String
    public let actorId: String?
    public let snippet: String
    public let label: String?
    public let seq: Int64?
    public let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case source, id, snippet, label, seq
        case channelId = "channel_id"
        case actorId = "actor_id"
        case createdAt = "created_at"
    }
}

public struct PushDevice: Codable, Identifiable, Sendable {
    public let id: String
    public let actorId: String
    public let platform: String
    public let deviceToken: String
    public let blindWake: Bool
    public let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case id, platform
        case actorId = "actor_id"
        case deviceToken = "device_token"
        case blindWake = "blind_wake"
        case createdAt = "created_at"
    }
}

// MARK: - API Responses

public struct HealthResponse: Codable, Sendable {
    public let ok: Bool
    public let service: String
    public let version: String
    public let authMode: String

    enum CodingKeys: String, CodingKey {
        case ok, service, version
        case authMode = "auth_mode"
    }
}

public struct NativeExchangeResponse: Codable, Sendable {
    public let deviceToken: String
    public let deviceTokenId: String
    public let user: AwenUser
    public let workspaces: [Workspace]

    enum CodingKeys: String, CodingKey {
        case user, workspaces
        case deviceToken = "device_token"
        case deviceTokenId = "device_token_id"
    }
}

public struct MeResponse: Codable, Sendable {
    public let actor: Actor
    public let workspace: Workspace
    public let workspaces: [Workspace]?
}

public struct UploadResponse: Codable, Sendable {
    public let attachment: Attachment
    public let uploadUrl: String
    public let downloadUrl: String

    enum CodingKeys: String, CodingKey {
        case attachment
        case uploadUrl = "upload_url"
        case downloadUrl = "download_url"
    }
}

public struct ActiveJamResponse: Codable, Sendable {
    public let active: Bool
    public let jam: Jam?
}

public struct JamJoinResponse: Codable, Sendable {
    public let jam: Jam
    public let livekitUrl: String
    public let token: String

    enum CodingKeys: String, CodingKey {
        case jam, token
        case livekitUrl = "livekit_url"
    }
}

// MARK: - WebSocket Frames & Event Types

public enum AwenEventType {
    public static let presenceUpdated = "presence.updated"
    public static let actorStatusUpdated = "actor.status_updated"
    public static let actorDndUpdated = "actor.dnd_updated"
    public static let channelCreated = "channel.created"
    public static let channelUpdated = "channel.updated"
    public static let channelPinAdded = "channel.pin_added"
    public static let channelPinRemoved = "channel.pin_removed"
    public static let channelStarUpdated = "channel.star_updated"
    public static let channelNotificationsUpdated = "channel.notifications_updated"
    public static let channelMemberRemoved = "channel.member_removed"
    public static let memberJoined = "member.joined"
    public static let messageCreated = "message.created"
    public static let messageUpdated = "message.updated"
    public static let messageDeleted = "message.deleted"
    public static let messageUnfurlsUpdated = "message.unfurls_updated"
    public static let reactionAdded = "reaction.added"
    public static let reactionRemoved = "reaction.removed"
    public static let reminderCreated = "reminder.created"
    public static let reminderDelivered = "reminder.delivered"
    public static let reminderTriggered = "reminder.triggered"
    public static let reminderDeleted = "reminder.deleted"
    public static let scheduledMessageCreated = "scheduled_message.created"
    public static let scheduledMessageSent = "scheduled_message.sent"
    public static let scheduledMessageCanceled = "scheduled_message.canceled"
    public static let workspaceEmojiAdded = "workspace.emoji_added"
    public static let workspaceEmojiRemoved = "workspace.emoji_removed"
    public static let emojiAdded = "emoji.added"
    public static let emojiCreated = "emoji.created"
    public static let emojiRemoved = "emoji.removed"
    public static let emojiDeleted = "emoji.deleted"
    public static let jamStarted = "jam.started"
    public static let jamEnded = "jam.ended"
    public static let jamTranscript = "jam.transcript"
    public static let agentDraft = "agent.draft"
    public static let agentDraftUpdated = "agent.draft_updated"
    public static let agentDraftResolved = "agent.draft_resolved"
    public static let agentSuggestion = "agent.suggestion"
    public static let agentSuggestionResolved = "agent.suggestion_resolved"
    public static let agentProfileUpdated = "agent.profile_updated"
    public static let agentStatus = "agent.status"
    public static let agentAutomationDue = "agent.automation_due"
}

public struct WsPresencePayload: Codable, Hashable, Sendable {
    public let actorId: String
    public let online: Bool

    public init(actorId: String, online: Bool) {
        self.actorId = actorId
        self.online = online
    }

    enum CodingKeys: String, CodingKey {
        case online
        case actorId = "actor_id"
    }
}

public struct WsServerFrame: Codable, Sendable {
    public let op: String // "hello" | "subscribed" | "event" | "ephemeral" | "pong" | "error"
    public let seq: Int64?
    public let latestSeq: Int64?
    public let workspaceId: String?
    public let event: AwenEvent?
    public let type: String?
    public let channelId: String?
    public let threadRootId: String?
    public let actorId: String?
    public let label: String?
    public let online: Bool?
    public let state: String?
    public let detail: String?
    public let payload: WsPresencePayload?
    public let agentStatusPayload: AgentStatus?
    public let ts: Int64?
    public let error: String?

    public var presenceActorId: String? {
        payload?.actorId ?? actorId
    }

    public var presenceOnline: Bool? {
        payload?.online ?? online
    }

    public var resolvedAgentStatus: AgentStatus? {
        if let agentStatusPayload {
            return agentStatusPayload
        }
        guard type == AwenEventType.agentStatus,
              let actorId, !actorId.isEmpty,
              let channelId, !channelId.isEmpty,
              let state, !state.isEmpty else {
            return nil
        }
        let updatedAt = ts ?? Int64(Date().timeIntervalSince1970)
        return AgentStatus(
            actorId: actorId,
            channelId: channelId,
            threadRootId: threadRootId,
            state: state,
            detail: detail,
            updatedAt: updatedAt,
            expiresAt: state == AgentStatusState.idle.rawValue ? nil : updatedAt + 60
        )
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.op = try container.decode(String.self, forKey: .op)
        self.seq = try container.decodeIfPresent(Int64.self, forKey: .seq)
        self.latestSeq = try container.decodeIfPresent(Int64.self, forKey: .latestSeq)
        self.workspaceId = try container.decodeIfPresent(String.self, forKey: .workspaceId)
        self.event = try container.decodeIfPresent(AwenEvent.self, forKey: .event)
        self.type = try container.decodeIfPresent(String.self, forKey: .type)
        self.channelId = try container.decodeIfPresent(String.self, forKey: .channelId)
        let rawRoot = try container.decodeIfPresent(String.self, forKey: .threadRootId)
        self.threadRootId = (rawRoot?.isEmpty == false) ? rawRoot : nil
        self.actorId = try container.decodeIfPresent(String.self, forKey: .actorId)
        let rawLabel = try container.decodeIfPresent(String.self, forKey: .label)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.label = (rawLabel?.isEmpty == false) ? rawLabel : nil
        self.online = try container.decodeIfPresent(Bool.self, forKey: .online)
        self.state = try container.decodeIfPresent(String.self, forKey: .state)
        let rawDetail = try container.decodeIfPresent(String.self, forKey: .detail)
        self.detail = (rawDetail?.isEmpty == false) ? rawDetail : nil
        self.payload = try? container.decodeIfPresent(WsPresencePayload.self, forKey: .payload)
        self.agentStatusPayload = try? container.decodeIfPresent(AgentStatus.self, forKey: .payload)
        self.ts = try container.decodeIfPresent(Int64.self, forKey: .ts)
        self.error = try container.decodeIfPresent(String.self, forKey: .error)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(op, forKey: .op)
        try container.encodeIfPresent(seq, forKey: .seq)
        try container.encodeIfPresent(latestSeq, forKey: .latestSeq)
        try container.encodeIfPresent(workspaceId, forKey: .workspaceId)
        try container.encodeIfPresent(event, forKey: .event)
        try container.encodeIfPresent(type, forKey: .type)
        try container.encodeIfPresent(channelId, forKey: .channelId)
        try container.encodeIfPresent(threadRootId, forKey: .threadRootId)
        try container.encodeIfPresent(actorId, forKey: .actorId)
        try container.encodeIfPresent(label, forKey: .label)
        try container.encodeIfPresent(online, forKey: .online)
        try container.encodeIfPresent(state, forKey: .state)
        try container.encodeIfPresent(detail, forKey: .detail)
        if let agentStatusPayload {
            try container.encode(agentStatusPayload, forKey: .payload)
        } else if let payload {
            try container.encode(payload, forKey: .payload)
        }
        try container.encodeIfPresent(ts, forKey: .ts)
        try container.encodeIfPresent(error, forKey: .error)
    }

    enum CodingKeys: String, CodingKey {
        case op, seq, event, type, label, online, state, detail, payload, ts, error
        case latestSeq = "latest_seq"
        case workspaceId = "workspace_id"
        case channelId = "channel_id"
        case threadRootId = "thread_root_id"
        case actorId = "actor_id"
    }
}

public struct WsActorStatusUpdatedPayload: Codable, Sendable {
    public let actorId: String
    public let statusText: String?
    public let statusEmoji: String?

    enum CodingKeys: String, CodingKey {
        case actorId = "actor_id"
        case statusText = "status_text"
        case statusEmoji = "status_emoji"
    }
}

public struct WsActorDndUpdatedPayload: Codable, Sendable {
    public let actorId: String
    public let dndUntil: Int64?

    enum CodingKeys: String, CodingKey {
        case actorId = "actor_id"
        case dndUntil = "dnd_until"
    }
}

public struct WsUnfurlsUpdatedPayload: Codable, Sendable {
    public let messageId: String
    public let channelId: String
    public let unfurls: [LinkUnfurl]?

    enum CodingKeys: String, CodingKey {
        case unfurls
        case messageId = "message_id"
        case channelId = "channel_id"
    }
}

public struct WsPinRemovedPayload: Codable, Sendable {
    public let channelId: String
    public let messageId: String

    enum CodingKeys: String, CodingKey {
        case channelId = "channel_id"
        case messageId = "message_id"
    }
}

public struct WsStarUpdatedPayload: Codable, Sendable {
    public let channelId: String
    public let starred: Bool

    enum CodingKeys: String, CodingKey {
        case starred
        case channelId = "channel_id"
    }
}

public struct WsMessageDeletedPayload: Codable, Sendable {
    public let messageId: String
    public let channelId: String
    public let threadRootId: String?

    enum CodingKeys: String, CodingKey {
        case messageId = "message_id"
        case channelId = "channel_id"
        case threadRootId = "thread_root_id"
    }
}

public struct WsMemberEventPayload: Codable, Sendable {
    public let channelId: String?
    public let actorId: String?

    enum CodingKeys: String, CodingKey {
        case channelId = "channel_id"
        case actorId = "actor_id"
    }
}

public struct WsEmojiRemovedPayload: Codable, Sendable {
    public let id: String?
    public let shortcode: String?
}

public struct WsIdPayload: Codable, Sendable {
    public let id: String?
    public let reminderId: String?
    public let scheduledId: String?

    enum CodingKeys: String, CodingKey {
        case id
        case reminderId = "reminder_id"
        case scheduledId = "scheduled_id"
    }
}
