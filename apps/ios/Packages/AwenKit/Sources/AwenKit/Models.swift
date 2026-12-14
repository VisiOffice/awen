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
    public let createdAt: Int64

    public var isAgent: Bool { kind == "agent" }
    public var isRevoked: Bool { status == "revoked" }

    enum CodingKeys: String, CodingKey {
        case id, kind, handle, status
        case workspaceId = "workspace_id"
        case userId = "user_id"
        case displayName = "display_name"
        case avatarUrl = "avatar_url"
        case ownerActorId = "owner_actor_id"
        case createdAt = "created_at"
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
    public var isPrivate: Bool { kind == "private" }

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

public struct Message: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let seq: Int64
    public let workspaceId: String
    public let channelId: String
    public let threadRootId: String?
    public let authorId: String
    public let body: String
    public let clientNonce: String?
    public let replyCount: Int
    public let editedAt: Int64?
    public let deletedAt: Int64?
    public let attachments: [Attachment]?
    public let reactions: [Reaction]?
    public let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case id, seq, body, attachments, reactions
        case workspaceId = "workspace_id"
        case channelId = "channel_id"
        case threadRootId = "thread_root_id"
        case authorId = "author_id"
        case clientNonce = "client_nonce"
        case replyCount = "reply_count"
        case editedAt = "edited_at"
        case deletedAt = "deleted_at"
        case createdAt = "created_at"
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
    public let snippet: String
    public let label: String?
    public let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case source, id, snippet, label
        case channelId = "channel_id"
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

public struct WsServerFrame: Codable, Sendable {
    public let op: String // "hello" | "subscribed" | "event" | "ephemeral" | "pong" | "error"
    public let seq: Int64?
    public let event: AwenEvent?
    public let type: String?
    public let channelId: String?
    public let actorId: String?
    public let error: String?

    enum CodingKeys: String, CodingKey {
        case op, seq, event, type, error
        case channelId = "channel_id"
        case actorId = "actor_id"
    }
}
