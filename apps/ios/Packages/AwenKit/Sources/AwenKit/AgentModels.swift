import Foundation

// MARK: - Agent Enums & Reference Metadata

public enum AgentAutonomy: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case onRequest = "on_request"
    case suggest = "suggest"
    case act = "act"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .onRequest: return "Only when asked"
        case .suggest: return "Suggest"
        case .act: return "Act"
        }
    }

    public var summaryDescription: String {
        switch self {
        case .onRequest: return "Acts only when @mentioned, DMed, or assigned."
        case .suggest: return "Watches its channels and proposes actions for a person to approve."
        case .act: return "May speak up and post proactively in its channels."
        }
    }

    public static func displayName(for raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return AgentAutonomy.onRequest.displayName }
        return AgentAutonomy(rawValue: raw)?.displayName ?? raw
    }
}

public enum AgentSendMode: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case draft = "draft"
    case direct = "direct"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .draft: return "Draft for approval"
        case .direct: return "Post directly"
        }
    }

    public var summaryDescription: String {
        switch self {
        case .draft: return "Posts a pending draft card that a human sends, edits, or discards."
        case .direct: return "Posts messages directly to the timeline under its own identity."
        }
    }

    public static func displayName(for raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return AgentSendMode.draft.displayName }
        return AgentSendMode(rawValue: raw)?.displayName ?? raw
    }
}

public enum AgentRuntime: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case hosted = "hosted"
    case external = "external"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hosted: return "Hosted runtime"
        case .external: return "External (MCP / CLI)"
        }
    }

    public var summaryDescription: String {
        switch self {
        case .hosted: return "Runs on the workspace hosted agent runtime with its configured model."
        case .external: return "Driven externally via bearer token, Claude Code, Codex, or custom MCP client."
        }
    }

    public static func displayName(for raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return AgentRuntime.hosted.displayName }
        return AgentRuntime(rawValue: raw)?.displayName ?? raw
    }
}

public enum AgentStatusState: String, Codable, Hashable, Sendable, CaseIterable {
    case thinking
    case searching
    case replying
    case working
    case idle

    public var verb: String { rawValue }

    public static func verb(for raw: String) -> String {
        AgentStatusState(rawValue: raw)?.verb ?? raw
    }
}

public struct AgentToolOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let description: String
    public let defaultSafe: Bool

    public init(id: String, label: String, description: String, defaultSafe: Bool) {
        self.id = id
        self.label = label
        self.description = description
        self.defaultSafe = defaultSafe
    }
}

public struct AgentCronPreset: Identifiable, Hashable, Sendable {
    public let label: String
    public let schedule: String
    public var id: String { schedule }

    public init(label: String, schedule: String) {
        self.label = label
        self.schedule = schedule
    }
}

public enum AgentDefaults {
    public static let defaultAllowedTools: [String] = [
        "read_messages",
        "read_sync_transcript",
        "search",
        "reply_in_thread",
        "react",
        "set_status",
        "create_draft",
        "create_suggestion",
        "search_pages",
        "read_page",
        "search_glossary",
    ]

    public static let toolOptions: [AgentToolOption] = [
        AgentToolOption(
            id: "read_messages",
            label: "Read messages",
            description: "Read channel history and threads where the agent is a member",
            defaultSafe: true
        ),
        AgentToolOption(
            id: "read_sync_transcript",
            label: "Read Sync transcripts",
            description: "Read spoken transcripts from Syncs in channels where the agent is a member",
            defaultSafe: true
        ),
        AgentToolOption(
            id: "search",
            label: "Search",
            description: "Search messages and Sync transcripts in accessible channels",
            defaultSafe: true
        ),
        AgentToolOption(
            id: "reply_in_thread",
            label: "Reply in thread",
            description: "Post replies inside an existing thread",
            defaultSafe: true
        ),
        AgentToolOption(
            id: "react",
            label: "React",
            description: "Add and remove emoji reactions on messages",
            defaultSafe: true
        ),
        AgentToolOption(
            id: "set_status",
            label: "Set live status",
            description: "Broadcast ephemeral activity indicators (thinking, searching, replying)",
            defaultSafe: true
        ),
        AgentToolOption(
            id: "create_draft",
            label: "Create drafts",
            description: "Propose draft messages for human review and approval",
            defaultSafe: true
        ),
        AgentToolOption(
            id: "create_suggestion",
            label: "Suggest actions",
            description: "Offer a suggestion card that a person can accept or dismiss",
            defaultSafe: true
        ),
        AgentToolOption(
            id: "search_pages",
            label: "Search pages",
            description: "Search VisiWrite pages the agent and the person asking can both read",
            defaultSafe: true
        ),
        AgentToolOption(
            id: "read_page",
            label: "Read pages",
            description: "Read a VisiWrite page the agent and the person asking can both read",
            defaultSafe: true
        ),
        AgentToolOption(
            id: "search_glossary",
            label: "Search glossary",
            description: "Look up team glossary terms in VisiWrite",
            defaultSafe: true
        ),
        AgentToolOption(
            id: "post_message",
            label: "Post messages",
            description: "Post top-level messages directly to channels without approval",
            defaultSafe: false
        ),
        AgentToolOption(
            id: "start_jam",
            label: "Start Syncs",
            description: "Start or join live audio/video Syncs in channels",
            defaultSafe: false
        ),
        AgentToolOption(
            id: "create_automation",
            label: "Create automations",
            description: "Create or modify scheduled recurring automations",
            defaultSafe: false
        ),
        AgentToolOption(
            id: "edit_page",
            label: "Edit pages",
            description: "Make small, sourced edits to VisiWrite pages",
            defaultSafe: false
        ),
        AgentToolOption(
            id: "create_page",
            label: "Create pages",
            description: "Create new VisiWrite pages, with links to the source messages",
            defaultSafe: false
        ),
        AgentToolOption(
            id: "page_history",
            label: "Page history",
            description: "Read a VisiWrite page's change history",
            defaultSafe: false
        ),
        AgentToolOption(
            id: "undo_page_change",
            label: "Undo own page edits",
            description: "Undo the agent's own changes to a VisiWrite page",
            defaultSafe: false
        )
    ]

    public static let modelSuggestions: [String] = [
        "anthropic/claude-opus-5-5",
        "anthropic/claude-sonnet-5-5",
        "anthropic/claude-haiku-5-5",
    ]

    public static let cronPresets: [AgentCronPreset] = [
        AgentCronPreset(label: "Hourly", schedule: "@hourly"),
        AgentCronPreset(label: "Daily 9am", schedule: "0 9 * * *"),
        AgentCronPreset(label: "Weekdays 9am", schedule: "0 9 * * 1-5"),
        AgentCronPreset(label: "Mon 9am", schedule: "0 9 * * 1"),
        AgentCronPreset(label: "Weekly", schedule: "@weekly"),
    ]

    public static func isUsingDefaultAllowedTools(_ tools: [String]) -> Bool {
        guard tools.count == defaultAllowedTools.count else { return false }
        let set = Set(tools)
        return defaultAllowedTools.allSatisfy { set.contains($0) }
    }
}

// MARK: - Message Approval

public struct MessageApproval: Codable, Hashable, Sendable {
    public let approvedBy: String
    public let edited: Bool
    public let draftId: String?

    public init(approvedBy: String, edited: Bool, draftId: String? = nil) {
        self.approvedBy = approvedBy
        self.edited = edited
        self.draftId = draftId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.approvedBy = try container.decode(String.self, forKey: .approvedBy)
        self.edited = try container.decodeIfPresent(Bool.self, forKey: .edited) ?? false
        let rawDraftId = try container.decodeIfPresent(String.self, forKey: .draftId)
        self.draftId = (rawDraftId?.isEmpty == false) ? rawDraftId : nil
    }

    enum CodingKeys: String, CodingKey {
        case edited
        case approvedBy = "approved_by"
        case draftId = "draft_id"
    }
}

// MARK: - Agent Profile

public struct AgentProfile: Codable, Identifiable, Hashable, Sendable {
    public let actorId: String
    public let workspaceId: String
    public let role: String?
    public let instructions: String
    public let model: String?
    public let autonomy: String
    public let sendMode: String
    public let runtime: String
    public let enabled: Bool
    public let dailyTurnBudget: Int?
    public let allowedTools: [String]?
    public let createdAt: Int64
    public let updatedAt: Int64

    public var id: String { actorId }

    public var effectiveAllowedTools: [String] {
        allowedTools ?? AgentDefaults.defaultAllowedTools
    }

    public var isUsingDefaultAllowedTools: Bool {
        allowedTools == nil || AgentDefaults.isUsingDefaultAllowedTools(allowedTools ?? [])
    }

    public var roleSummary: String {
        let trimmedRole = role?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let source: String
        if !trimmedRole.isEmpty {
            source = trimmedRole
        } else {
            source = instructions
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty }) ?? ""
        }
        guard source.count > 72 else { return source }
        let prefix = source.prefix(71).trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(prefix)…"
    }

    public init(
        actorId: String,
        workspaceId: String,
        role: String? = nil,
        instructions: String = "",
        model: String? = nil,
        autonomy: String = AgentAutonomy.onRequest.rawValue,
        sendMode: String = AgentSendMode.draft.rawValue,
        runtime: String = AgentRuntime.hosted.rawValue,
        enabled: Bool = true,
        dailyTurnBudget: Int? = nil,
        allowedTools: [String]? = nil,
        createdAt: Int64 = 0,
        updatedAt: Int64 = 0
    ) {
        self.actorId = actorId
        self.workspaceId = workspaceId
        self.role = (role?.isEmpty == false) ? role : nil
        self.instructions = instructions
        self.model = (model?.isEmpty == false) ? model : nil
        self.autonomy = autonomy
        self.sendMode = sendMode
        self.runtime = runtime
        self.enabled = enabled
        self.dailyTurnBudget = dailyTurnBudget
        self.allowedTools = allowedTools
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.actorId = try container.decode(String.self, forKey: .actorId)
        self.workspaceId = try container.decode(String.self, forKey: .workspaceId)
        let rawRole = try container.decodeIfPresent(String.self, forKey: .role)
        self.role = (rawRole?.isEmpty == false) ? rawRole : nil
        self.instructions = try container.decodeIfPresent(String.self, forKey: .instructions) ?? ""
        let rawModel = try container.decodeIfPresent(String.self, forKey: .model)
        self.model = (rawModel?.isEmpty == false) ? rawModel : nil
        self.autonomy = try container.decodeIfPresent(String.self, forKey: .autonomy) ?? AgentAutonomy.onRequest.rawValue
        self.sendMode = try container.decodeIfPresent(String.self, forKey: .sendMode) ?? AgentSendMode.draft.rawValue
        self.runtime = try container.decodeIfPresent(String.self, forKey: .runtime) ?? AgentRuntime.hosted.rawValue
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.dailyTurnBudget = try container.decodeIfPresent(Int.self, forKey: .dailyTurnBudget)
        self.allowedTools = try container.decodeIfPresent([String].self, forKey: .allowedTools)
        self.createdAt = try container.decodeIfPresent(Int64.self, forKey: .createdAt) ?? 0
        self.updatedAt = try container.decodeIfPresent(Int64.self, forKey: .updatedAt) ?? 0
    }

    enum CodingKeys: String, CodingKey {
        case role, instructions, model, autonomy, runtime, enabled
        case actorId = "actor_id"
        case workspaceId = "workspace_id"
        case sendMode = "send_mode"
        case dailyTurnBudget = "daily_turn_budget"
        case allowedTools = "allowed_tools"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

public enum PatchField<T: Encodable & Sendable>: Sendable {
    case unchanged
    case set(T)
    case clear
}

public struct AgentProfilePatch: Encodable, Sendable {
    public var instructions: String?
    public var model: PatchField<String>
    public var autonomy: String?
    public var sendMode: String?
    public var runtime: String?
    public var enabled: Bool?
    public var dailyTurnBudget: PatchField<Int>
    public var allowedTools: PatchField<[String]>

    public init(
        instructions: String? = nil,
        model: PatchField<String> = .unchanged,
        autonomy: String? = nil,
        sendMode: String? = nil,
        runtime: String? = nil,
        enabled: Bool? = nil,
        dailyTurnBudget: PatchField<Int> = .unchanged,
        allowedTools: PatchField<[String]> = .unchanged
    ) {
        self.instructions = instructions
        self.model = model
        self.autonomy = autonomy
        self.sendMode = sendMode
        self.runtime = runtime
        self.enabled = enabled
        self.dailyTurnBudget = dailyTurnBudget
        self.allowedTools = allowedTools
    }

    enum CodingKeys: String, CodingKey {
        case instructions, model, autonomy, runtime, enabled
        case sendMode = "send_mode"
        case dailyTurnBudget = "daily_turn_budget"
        case allowedTools = "allowed_tools"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let instructions {
            try container.encode(instructions, forKey: .instructions)
        }
        switch model {
        case .unchanged: break
        case let .set(value): try container.encode(value, forKey: .model)
        case .clear: try container.encodeNil(forKey: .model)
        }
        if let autonomy {
            try container.encode(autonomy, forKey: .autonomy)
        }
        if let sendMode {
            try container.encode(sendMode, forKey: .sendMode)
        }
        if let runtime {
            try container.encode(runtime, forKey: .runtime)
        }
        if let enabled {
            try container.encode(enabled, forKey: .enabled)
        }
        switch dailyTurnBudget {
        case .unchanged: break
        case let .set(value): try container.encode(value, forKey: .dailyTurnBudget)
        case .clear: try container.encodeNil(forKey: .dailyTurnBudget)
        }
        switch allowedTools {
        case .unchanged: break
        case let .set(value): try container.encode(value, forKey: .allowedTools)
        case .clear: try container.encodeNil(forKey: .allowedTools)
        }
    }
}

// MARK: - Agent Drafts

public struct AgentDraft: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let workspaceId: String
    public let channelId: String
    public let threadRootId: String?
    public let agentActorId: String
    public let body: String
    public let state: String // "pending" | "sending" | "sent" | "edited_sent" | "discarded" | "failed" | "voided"
    public let deliveryMode: String // "awen" | "external"
    public let externalRef: String?
    public let internalNote: Bool
    public let edited: Bool
    public let deliveryError: String?
    public let voidReason: String?
    public let sendingTimedOut: Bool
    public let resolvedBy: String?
    public let resolvedAt: Int64?
    public let messageId: String?
    public let createdAt: Int64

    public var isPending: Bool { state == "pending" }
    public var isSending: Bool { state == "sending" }
    public var isFailed: Bool { state == "failed" }
    public var isVisible: Bool { state == "pending" || state == "sending" || state == "failed" }

    public func isSendingTimedOut(nowUnix: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
        if sendingTimedOut { return true }
        guard isSending, let resolvedAt, resolvedAt > 0 else { return false }
        return nowUnix - resolvedAt >= 60
    }

    public var normalizedThreadRootId: String? {
        guard let threadRootId, !threadRootId.isEmpty else { return nil }
        return threadRootId
    }

    public init(
        id: String,
        workspaceId: String,
        channelId: String,
        threadRootId: String? = nil,
        agentActorId: String,
        body: String,
        state: String = "pending",
        deliveryMode: String = "awen",
        externalRef: String? = nil,
        internalNote: Bool = false,
        edited: Bool = false,
        deliveryError: String? = nil,
        voidReason: String? = nil,
        sendingTimedOut: Bool = false,
        resolvedBy: String? = nil,
        resolvedAt: Int64? = nil,
        messageId: String? = nil,
        createdAt: Int64
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.channelId = channelId
        self.threadRootId = (threadRootId?.isEmpty == false) ? threadRootId : nil
        self.agentActorId = agentActorId
        self.body = body
        self.state = state
        self.deliveryMode = deliveryMode.isEmpty ? "awen" : deliveryMode
        self.externalRef = (externalRef?.isEmpty == false) ? externalRef : nil
        self.internalNote = internalNote
        self.edited = edited
        self.deliveryError = (deliveryError?.isEmpty == false) ? deliveryError : nil
        self.voidReason = (voidReason?.isEmpty == false) ? voidReason : nil
        self.sendingTimedOut = sendingTimedOut
        self.resolvedBy = (resolvedBy?.isEmpty == false) ? resolvedBy : nil
        self.resolvedAt = resolvedAt
        self.messageId = (messageId?.isEmpty == false) ? messageId : nil
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.workspaceId = try container.decode(String.self, forKey: .workspaceId)
        self.channelId = try container.decode(String.self, forKey: .channelId)
        let rawRoot = try container.decodeIfPresent(String.self, forKey: .threadRootId)
        self.threadRootId = (rawRoot?.isEmpty == false) ? rawRoot : nil
        self.agentActorId = try container.decode(String.self, forKey: .agentActorId)
        self.body = try container.decodeIfPresent(String.self, forKey: .body) ?? ""
        self.state = try container.decodeIfPresent(String.self, forKey: .state) ?? "pending"
        let rawMode = try container.decodeIfPresent(String.self, forKey: .deliveryMode)
        self.deliveryMode = (rawMode?.isEmpty == false) ? rawMode! : "awen"
        let rawExtRef = try container.decodeIfPresent(String.self, forKey: .externalRef)
        self.externalRef = (rawExtRef?.isEmpty == false) ? rawExtRef : nil
        self.internalNote = try container.decodeIfPresent(Bool.self, forKey: .internalNote) ?? false
        self.edited = try container.decodeIfPresent(Bool.self, forKey: .edited) ?? false
        let rawDeliveryErr = try container.decodeIfPresent(String.self, forKey: .deliveryError)
        self.deliveryError = (rawDeliveryErr?.isEmpty == false) ? rawDeliveryErr : nil
        let rawVoidReason = try container.decodeIfPresent(String.self, forKey: .voidReason)
        self.voidReason = (rawVoidReason?.isEmpty == false) ? rawVoidReason : nil
        self.sendingTimedOut = try container.decodeIfPresent(Bool.self, forKey: .sendingTimedOut) ?? false
        let rawResolvedBy = try container.decodeIfPresent(String.self, forKey: .resolvedBy)
        self.resolvedBy = (rawResolvedBy?.isEmpty == false) ? rawResolvedBy : nil
        self.resolvedAt = try container.decodeIfPresent(Int64.self, forKey: .resolvedAt)
        let rawMessageId = try container.decodeIfPresent(String.self, forKey: .messageId)
        self.messageId = (rawMessageId?.isEmpty == false) ? rawMessageId : nil
        self.createdAt = try container.decodeIfPresent(Int64.self, forKey: .createdAt) ?? 0
    }

    enum CodingKeys: String, CodingKey {
        case id, body, state, edited
        case workspaceId = "workspace_id"
        case channelId = "channel_id"
        case threadRootId = "thread_root_id"
        case agentActorId = "agent_actor_id"
        case deliveryMode = "delivery_mode"
        case externalRef = "external_ref"
        case internalNote = "internal"
        case deliveryError = "delivery_error"
        case voidReason = "void_reason"
        case sendingTimedOut = "sending_timed_out"
        case resolvedBy = "resolved_by"
        case resolvedAt = "resolved_at"
        case messageId = "message_id"
        case createdAt = "created_at"
    }
}

public struct DraftSendResponse: Codable, Hashable, Sendable {
    public let draft: AgentDraft
    public let message: Message?

    public init(draft: AgentDraft, message: Message? = nil) {
        self.draft = draft
        self.message = message
    }
}

// MARK: - Agent Live Status

public struct AgentStatus: Codable, Identifiable, Hashable, Sendable {
    public let actorId: String
    public let channelId: String
    public let threadRootId: String?
    public let state: String // "thinking" | "searching" | "replying" | "working" | "idle"
    public let detail: String?
    public let updatedAt: Int64
    public let expiresAt: Int64?

    public var id: String { statusKey }

    public var normalizedThreadRootId: String? {
        guard let threadRootId, !threadRootId.isEmpty else { return nil }
        return threadRootId
    }

    public var statusKey: String {
        "\(actorId):\(channelId):\(normalizedThreadRootId ?? "")"
    }

    public var isIdle: Bool {
        state == AgentStatusState.idle.rawValue
    }

    public func isExpired(nowUnix: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
        guard let expiresAt, expiresAt > 0 else { return false }
        return expiresAt <= nowUnix
    }

    public func formattedLine(actorDisplayName: String) -> String {
        let verb = AgentStatusState.verb(for: state)
        let trimmedDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedDetail.isEmpty {
            return "\(actorDisplayName) is \(verb) — \(trimmedDetail)"
        }
        return "\(actorDisplayName) is \(verb)…"
    }

    public init(
        actorId: String,
        channelId: String,
        threadRootId: String? = nil,
        state: String,
        detail: String? = nil,
        updatedAt: Int64,
        expiresAt: Int64? = nil
    ) {
        self.actorId = actorId
        self.channelId = channelId
        self.threadRootId = (threadRootId?.isEmpty == false) ? threadRootId : nil
        self.state = state
        self.detail = (detail?.isEmpty == false) ? detail : nil
        self.updatedAt = updatedAt
        self.expiresAt = expiresAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.actorId = try container.decode(String.self, forKey: .actorId)
        self.channelId = try container.decode(String.self, forKey: .channelId)
        let rawRoot = try container.decodeIfPresent(String.self, forKey: .threadRootId)
        self.threadRootId = (rawRoot?.isEmpty == false) ? rawRoot : nil
        self.state = try container.decode(String.self, forKey: .state)
        let rawDetail = try container.decodeIfPresent(String.self, forKey: .detail)
        self.detail = (rawDetail?.isEmpty == false) ? rawDetail : nil
        self.updatedAt = try container.decodeIfPresent(Int64.self, forKey: .updatedAt) ?? 0
        self.expiresAt = try container.decodeIfPresent(Int64.self, forKey: .expiresAt)
    }

    enum CodingKeys: String, CodingKey {
        case state, detail
        case actorId = "actor_id"
        case channelId = "channel_id"
        case threadRootId = "thread_root_id"
        case updatedAt = "updated_at"
        case expiresAt = "expires_at"
    }
}

// MARK: - Agent Scheduled Automations

public struct AgentAutomation: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let workspaceId: String
    public let agentActorId: String
    public let schedule: String
    public let timezone: String
    public let channelId: String
    public let prompt: String
    public let enabled: Bool
    public let nextRunAt: Int64
    public let lastRunAt: Int64?
    public let lastResult: String?
    public let createdBy: String
    public let createdAt: Int64
    public let updatedAt: Int64

    public init(
        id: String,
        workspaceId: String,
        agentActorId: String,
        schedule: String,
        timezone: String,
        channelId: String,
        prompt: String,
        enabled: Bool,
        nextRunAt: Int64,
        lastRunAt: Int64? = nil,
        lastResult: String? = nil,
        createdBy: String,
        createdAt: Int64,
        updatedAt: Int64
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.agentActorId = agentActorId
        self.schedule = schedule
        self.timezone = timezone
        self.channelId = channelId
        self.prompt = prompt
        self.enabled = enabled
        self.nextRunAt = nextRunAt
        self.lastRunAt = lastRunAt
        self.lastResult = (lastResult?.isEmpty == false) ? lastResult : nil
        self.createdBy = createdBy
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.workspaceId = try container.decode(String.self, forKey: .workspaceId)
        self.agentActorId = try container.decode(String.self, forKey: .agentActorId)
        self.schedule = try container.decode(String.self, forKey: .schedule)
        self.timezone = try container.decodeIfPresent(String.self, forKey: .timezone) ?? "UTC"
        self.channelId = try container.decode(String.self, forKey: .channelId)
        self.prompt = try container.decode(String.self, forKey: .prompt)
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.nextRunAt = try container.decodeIfPresent(Int64.self, forKey: .nextRunAt) ?? 0
        let rawLastRun = try container.decodeIfPresent(Int64.self, forKey: .lastRunAt)
        self.lastRunAt = (rawLastRun ?? 0) > 0 ? rawLastRun : nil
        let rawResult = try container.decodeIfPresent(String.self, forKey: .lastResult)
        self.lastResult = (rawResult?.isEmpty == false) ? rawResult : nil
        self.createdBy = try container.decodeIfPresent(String.self, forKey: .createdBy) ?? ""
        self.createdAt = try container.decodeIfPresent(Int64.self, forKey: .createdAt) ?? 0
        self.updatedAt = try container.decodeIfPresent(Int64.self, forKey: .updatedAt) ?? 0
    }

    enum CodingKeys: String, CodingKey {
        case id, schedule, timezone, prompt, enabled
        case workspaceId = "workspace_id"
        case agentActorId = "agent_actor_id"
        case channelId = "channel_id"
        case nextRunAt = "next_run_at"
        case lastRunAt = "last_run_at"
        case lastResult = "last_result"
        case createdBy = "created_by"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

public struct AgentAutomationCreate: Encodable, Sendable {
    public let agentActorId: String
    public let schedule: String
    public let timezone: String
    public let channelId: String
    public let prompt: String
    public let enabled: Bool

    public init(
        agentActorId: String,
        schedule: String,
        timezone: String,
        channelId: String,
        prompt: String,
        enabled: Bool = true
    ) {
        self.agentActorId = agentActorId
        self.schedule = schedule
        self.timezone = timezone
        self.channelId = channelId
        self.prompt = prompt
        self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey {
        case schedule, timezone, prompt, enabled
        case agentActorId = "agent_actor_id"
        case channelId = "channel_id"
    }
}

public struct AgentAutomationPatch: Encodable, Sendable {
    public var schedule: String?
    public var timezone: String?
    public var channelId: String?
    public var prompt: String?
    public var enabled: Bool?

    public init(
        schedule: String? = nil,
        timezone: String? = nil,
        channelId: String? = nil,
        prompt: String? = nil,
        enabled: Bool? = nil
    ) {
        self.schedule = schedule
        self.timezone = timezone
        self.channelId = channelId
        self.prompt = prompt
        self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey {
        case schedule, timezone, prompt, enabled
        case channelId = "channel_id"
    }
}

public struct AutomationRunResponse: Codable, Sendable {
    public let automation: AgentAutomation
    public let event: AwenEvent

    public init(automation: AgentAutomation, event: AwenEvent) {
        self.automation = automation
        self.event = event
    }
}

// MARK: - Proactive Suggestions & Per-Channel Autonomy

public struct AgentSuggestion: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let workspaceId: String
    public let channelId: String
    public let threadRootId: String?
    public let agentActorId: String
    public let summary: String
    public let proposedAction: String
    public let state: String // "pending" | "accepted" | "dismissed" | "expired"
    public let resolvedBy: String?
    public let resolvedAt: Int64?
    public let createdAt: Int64
    public let expiresAt: Int64?

    public var isPending: Bool { state == "pending" }

    public var normalizedThreadRootId: String? {
        guard let threadRootId, !threadRootId.isEmpty else { return nil }
        return threadRootId
    }

    public init(
        id: String,
        workspaceId: String,
        channelId: String,
        threadRootId: String? = nil,
        agentActorId: String,
        summary: String,
        proposedAction: String,
        state: String = "pending",
        resolvedBy: String? = nil,
        resolvedAt: Int64? = nil,
        createdAt: Int64,
        expiresAt: Int64? = nil
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.channelId = channelId
        self.threadRootId = (threadRootId?.isEmpty == false) ? threadRootId : nil
        self.agentActorId = agentActorId
        self.summary = summary
        self.proposedAction = proposedAction
        self.state = state
        self.resolvedBy = (resolvedBy?.isEmpty == false) ? resolvedBy : nil
        self.resolvedAt = resolvedAt
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.workspaceId = try container.decodeIfPresent(String.self, forKey: .workspaceId) ?? ""
        self.channelId = try container.decode(String.self, forKey: .channelId)
        let rawRoot = try container.decodeIfPresent(String.self, forKey: .threadRootId)
        self.threadRootId = (rawRoot?.isEmpty == false) ? rawRoot : nil
        self.agentActorId = try container.decode(String.self, forKey: .agentActorId)
        self.summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? ""
        self.proposedAction = try container.decodeIfPresent(String.self, forKey: .proposedAction) ?? ""
        self.state = try container.decodeIfPresent(String.self, forKey: .state) ?? "pending"
        let rawResolvedBy = try container.decodeIfPresent(String.self, forKey: .resolvedBy)
        self.resolvedBy = (rawResolvedBy?.isEmpty == false) ? rawResolvedBy : nil
        self.resolvedAt = try container.decodeIfPresent(Int64.self, forKey: .resolvedAt)
        self.createdAt = try container.decodeIfPresent(Int64.self, forKey: .createdAt) ?? 0
        self.expiresAt = try container.decodeIfPresent(Int64.self, forKey: .expiresAt)
    }

    enum CodingKeys: String, CodingKey {
        case id, summary, state
        case workspaceId = "workspace_id"
        case channelId = "channel_id"
        case threadRootId = "thread_root_id"
        case agentActorId = "agent_actor_id"
        case proposedAction = "proposed_action"
        case resolvedBy = "resolved_by"
        case resolvedAt = "resolved_at"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
    }
}

public struct SuggestionAcceptResponse: Codable, Hashable, Sendable {
    public let suggestion: AgentSuggestion

    public init(suggestion: AgentSuggestion) {
        self.suggestion = suggestion
    }
}

public struct AgentChannelAutonomy: Codable, Identifiable, Hashable, Sendable {
    public let workspaceId: String
    public let agentActorId: String
    public let channelId: String
    public let autonomy: String // "on_request" | "suggest" | "act"
    public let updatedBy: String?
    public let updatedAt: Int64

    public var id: String { "\(agentActorId):\(channelId)" }

    public init(
        workspaceId: String,
        agentActorId: String,
        channelId: String,
        autonomy: String,
        updatedBy: String? = nil,
        updatedAt: Int64 = 0
    ) {
        self.workspaceId = workspaceId
        self.agentActorId = agentActorId
        self.channelId = channelId
        self.autonomy = autonomy
        self.updatedBy = (updatedBy?.isEmpty == false) ? updatedBy : nil
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.workspaceId = try container.decodeIfPresent(String.self, forKey: .workspaceId) ?? ""
        self.agentActorId = try container.decode(String.self, forKey: .agentActorId)
        self.channelId = try container.decode(String.self, forKey: .channelId)
        self.autonomy = try container.decode(String.self, forKey: .autonomy)
        let rawUpdatedBy = try container.decodeIfPresent(String.self, forKey: .updatedBy)
        self.updatedBy = (rawUpdatedBy?.isEmpty == false) ? rawUpdatedBy : nil
        self.updatedAt = try container.decodeIfPresent(Int64.self, forKey: .updatedAt) ?? 0
    }

    enum CodingKeys: String, CodingKey {
        case autonomy
        case workspaceId = "workspace_id"
        case agentActorId = "agent_actor_id"
        case channelId = "channel_id"
        case updatedBy = "updated_by"
        case updatedAt = "updated_at"
    }
}

public struct ChannelAutonomyResponse: Codable, Hashable, Sendable {
    public let agentActorId: String
    public let channelId: String
    public let override: String?
    public let profileAutonomy: String
    public let effectiveAutonomy: String
    public let updatedBy: String?
    public let updatedAt: Int64?

    public init(
        agentActorId: String,
        channelId: String,
        override: String? = nil,
        profileAutonomy: String,
        effectiveAutonomy: String,
        updatedBy: String? = nil,
        updatedAt: Int64? = nil
    ) {
        self.agentActorId = agentActorId
        self.channelId = channelId
        self.override = (override?.isEmpty == false) ? override : nil
        self.profileAutonomy = profileAutonomy
        self.effectiveAutonomy = effectiveAutonomy
        self.updatedBy = (updatedBy?.isEmpty == false) ? updatedBy : nil
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.agentActorId = try container.decode(String.self, forKey: .agentActorId)
        self.channelId = try container.decode(String.self, forKey: .channelId)
        let rawOverride = try container.decodeIfPresent(String.self, forKey: .override)
        self.override = (rawOverride?.isEmpty == false) ? rawOverride : nil
        self.profileAutonomy = try container.decodeIfPresent(String.self, forKey: .profileAutonomy) ?? AgentAutonomy.onRequest.rawValue
        self.effectiveAutonomy = try container.decodeIfPresent(String.self, forKey: .effectiveAutonomy) ?? self.profileAutonomy
        let rawUpdatedBy = try container.decodeIfPresent(String.self, forKey: .updatedBy)
        self.updatedBy = (rawUpdatedBy?.isEmpty == false) ? rawUpdatedBy : nil
        self.updatedAt = try container.decodeIfPresent(Int64.self, forKey: .updatedAt)
    }

    enum CodingKeys: String, CodingKey {
        case override
        case agentActorId = "agent_actor_id"
        case channelId = "channel_id"
        case profileAutonomy = "profile_autonomy"
        case effectiveAutonomy = "effective_autonomy"
        case updatedBy = "updated_by"
        case updatedAt = "updated_at"
    }
}

public struct AgentAutonomyListResponse: Codable, Hashable, Sendable {
    public let agentActorId: String
    public let profileAutonomy: String
    public let overrides: [AgentChannelAutonomy]

    public init(
        agentActorId: String,
        profileAutonomy: String,
        overrides: [AgentChannelAutonomy] = []
    ) {
        self.agentActorId = agentActorId
        self.profileAutonomy = profileAutonomy
        self.overrides = overrides
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.agentActorId = try container.decode(String.self, forKey: .agentActorId)
        self.profileAutonomy = try container.decodeIfPresent(String.self, forKey: .profileAutonomy) ?? AgentAutonomy.onRequest.rawValue
        self.overrides = try container.decodeIfPresent([AgentChannelAutonomy].self, forKey: .overrides) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case overrides
        case agentActorId = "agent_actor_id"
        case profileAutonomy = "profile_autonomy"
    }
}
