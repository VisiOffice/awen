package app.visioffice.awen.data

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject

// MARK: - Agent Enums & Defaults

enum class AgentAutonomy(
    val wireValue: String,
    val displayName: String,
    val summaryDescription: String,
) {
    ON_REQUEST(
        wireValue = "on_request",
        displayName = "Only when asked",
        summaryDescription = "Acts only when @mentioned, DMed, or assigned.",
    ),
    SUGGEST(
        wireValue = "suggest",
        displayName = "Suggest",
        summaryDescription = "Watches its channels and proposes actions for a person to approve.",
    ),
    ACT(
        wireValue = "act",
        displayName = "Act",
        summaryDescription = "May speak up and post proactively in its channels.",
    ),
    ;

    companion object {
        fun fromWire(raw: String?): AgentAutonomy? =
            entries.firstOrNull { it.wireValue == raw }

        fun displayName(raw: String?): String {
            if (raw.isNullOrBlank()) return ON_REQUEST.displayName
            return fromWire(raw)?.displayName ?: raw
        }
    }
}

enum class AgentSendMode(
    val wireValue: String,
    val displayName: String,
    val summaryDescription: String,
) {
    DRAFT(
        wireValue = "draft",
        displayName = "Draft for approval",
        summaryDescription = "Posts a pending draft card that a human sends, edits, or discards.",
    ),
    DIRECT(
        wireValue = "direct",
        displayName = "Post directly",
        summaryDescription = "Posts messages directly to the timeline under its own identity.",
    ),
    ;

    companion object {
        fun fromWire(raw: String?): AgentSendMode? =
            entries.firstOrNull { it.wireValue == raw }

        fun displayName(raw: String?): String {
            if (raw.isNullOrBlank()) return DRAFT.displayName
            return fromWire(raw)?.displayName ?: raw
        }
    }
}

enum class AgentRuntime(
    val wireValue: String,
    val displayName: String,
    val summaryDescription: String,
) {
    HOSTED(
        wireValue = "hosted",
        displayName = "Hosted runtime",
        summaryDescription = "Runs on the workspace hosted agent runtime with its configured model.",
    ),
    EXTERNAL(
        wireValue = "external",
        displayName = "External (MCP / CLI)",
        summaryDescription = "Driven externally via bearer token, Claude Code, Codex, or custom MCP client.",
    ),
    ;

    companion object {
        fun fromWire(raw: String?): AgentRuntime? =
            entries.firstOrNull { it.wireValue == raw }

        fun displayName(raw: String?, clientName: String? = null): String {
            val cleanClient = clientName?.trim().orEmpty()
            if (cleanClient.isNotEmpty()) {
                return "Runs on $cleanClient"
            }
            if (raw.isNullOrBlank()) return HOSTED.displayName
            return fromWire(raw)?.displayName ?: raw
        }
    }
}

enum class AgentStatusState(val wireValue: String) {
    THINKING("thinking"),
    SEARCHING("searching"),
    REPLYING("replying"),
    WORKING("working"),
    IDLE("idle"),
    ;

    companion object {
        fun verb(raw: String): String =
            entries.firstOrNull { it.wireValue == raw }?.wireValue ?: raw.ifBlank { "working" }
    }
}

data class AgentToolOption(
    val id: String,
    val label: String,
    val description: String,
    val defaultSafe: Boolean,
)

data class AgentCronPreset(
    val label: String,
    val schedule: String,
)

object AgentDefaults {
    // Must stay identical to DEFAULT_AGENT_ALLOWED_TOOLS in server/store_agent_profiles.odin.
    val DEFAULT_ALLOWED_TOOLS: List<String> = listOf(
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
    )

    val TOOL_OPTIONS: List<AgentToolOption> = listOf(
        AgentToolOption(
            id = "read_messages",
            label = "Read messages",
            description = "Read channel history and threads where the agent is a member",
            defaultSafe = true,
        ),
        AgentToolOption(
            id = "read_sync_transcript",
            label = "Read Sync transcripts",
            description = "Read spoken transcripts from Syncs in channels where the agent is a member",
            defaultSafe = true,
        ),
        AgentToolOption(
            id = "search",
            label = "Search",
            description = "Search messages and Sync transcripts in accessible channels",
            defaultSafe = true,
        ),
        AgentToolOption(
            id = "reply_in_thread",
            label = "Reply in thread",
            description = "Post replies inside an existing thread",
            defaultSafe = true,
        ),
        AgentToolOption(
            id = "react",
            label = "React",
            description = "Add and remove emoji reactions on messages",
            defaultSafe = true,
        ),
        AgentToolOption(
            id = "set_status",
            label = "Set live status",
            description = "Broadcast ephemeral activity indicators (thinking, searching, replying)",
            defaultSafe = true,
        ),
        AgentToolOption(
            id = "create_draft",
            label = "Create drafts",
            description = "Propose draft messages for human review and approval",
            defaultSafe = true,
        ),
        AgentToolOption(
            id = "create_suggestion",
            label = "Suggest actions",
            description = "Offer a suggestion card that a person can accept or dismiss",
            defaultSafe = true,
        ),
        AgentToolOption(
            id = "search_pages",
            label = "Search pages",
            description = "Search VisiWrite pages the agent and the person asking can both read",
            defaultSafe = true,
        ),
        AgentToolOption(
            id = "read_page",
            label = "Read pages",
            description = "Read a VisiWrite page the agent and the person asking can both read",
            defaultSafe = true,
        ),
        AgentToolOption(
            id = "search_glossary",
            label = "Search glossary",
            description = "Look up team glossary terms in VisiWrite",
            defaultSafe = true,
        ),
        AgentToolOption(
            id = "post_message",
            label = "Post messages",
            description = "Post top-level messages directly to channels without approval",
            defaultSafe = false,
        ),
        AgentToolOption(
            id = "start_jam",
            label = "Start Syncs",
            description = "Start or join live audio/video Syncs in channels",
            defaultSafe = false,
        ),
        AgentToolOption(
            id = "create_automation",
            label = "Create automations",
            description = "Create or modify scheduled recurring automations",
            defaultSafe = false,
        ),
        AgentToolOption(
            id = "edit_page",
            label = "Edit pages",
            description = "Make small, sourced edits to VisiWrite pages",
            defaultSafe = false,
        ),
        AgentToolOption(
            id = "create_page",
            label = "Create pages",
            description = "Create new VisiWrite pages, with links to the source messages",
            defaultSafe = false,
        ),
        AgentToolOption(
            id = "page_history",
            label = "Page history",
            description = "Read a VisiWrite page's change history",
            defaultSafe = false,
        ),
        AgentToolOption(
            id = "undo_page_change",
            label = "Undo own page edits",
            description = "Undo the agent's own changes to a VisiWrite page",
            defaultSafe = false,
        ),
    )

    val MODEL_SUGGESTIONS: List<String> = listOf(
        "anthropic/claude-opus-5-5",
        "anthropic/claude-sonnet-5-5",
        "anthropic/claude-haiku-5-5",
    )

    val CRON_PRESETS: List<AgentCronPreset> = listOf(
        AgentCronPreset(label = "Hourly", schedule = "@hourly"),
        AgentCronPreset(label = "Daily 9am", schedule = "0 9 * * *"),
        AgentCronPreset(label = "Weekdays 9am", schedule = "0 9 * * 1-5"),
        AgentCronPreset(label = "Mon 9am", schedule = "0 9 * * 1"),
        AgentCronPreset(label = "Weekly", schedule = "@weekly"),
    )

    fun isUsingDefaultAllowedTools(tools: Collection<String>): Boolean {
        if (tools.size != DEFAULT_ALLOWED_TOOLS.size) return false
        val set = tools.toSet()
        return set.size == DEFAULT_ALLOWED_TOOLS.size && DEFAULT_ALLOWED_TOOLS.all { it in set }
    }
}

// MARK: - Message Approval

@Serializable
data class MessageApproval(
    @SerialName("approved_by") val approvedBy: String,
    val edited: Boolean = false,
    @SerialName("draft_id") val draftId: String? = null,
)

// MARK: - Agent Profile & Create / Patch Payloads

@Serializable
data class AgentProfile(
    @SerialName("actor_id") val actorId: String,
    @SerialName("workspace_id") val workspaceId: String = "",
    val role: String? = null,
    val instructions: String = "",
    val model: String? = null,
    val autonomy: String = AgentAutonomy.ON_REQUEST.wireValue,
    @SerialName("send_mode") val sendMode: String = AgentSendMode.DRAFT.wireValue,
    val runtime: String = AgentRuntime.HOSTED.wireValue,
    val enabled: Boolean = true,
    @SerialName("daily_turn_budget") val dailyTurnBudget: Int? = null,
    @SerialName("allowed_tools") val allowedTools: List<String>? = null,
    @SerialName("client_name") val clientName: String? = null,
    @SerialName("accounts_agent_id") val accountsAgentId: String? = null,
    @SerialName("created_at") val createdAt: Long = 0L,
    @SerialName("updated_at") val updatedAt: Long = 0L,
) {
    val effectiveAllowedTools: List<String>
        get() = allowedTools ?: AgentDefaults.DEFAULT_ALLOWED_TOOLS

    val isUsingDefaultAllowedTools: Boolean
        get() = allowedTools == null || AgentDefaults.isUsingDefaultAllowedTools(allowedTools)

    val normalizedModel: String?
        get() = model?.trim()?.takeIf { it.isNotEmpty() }

    val normalizedClientName: String?
        get() = clientName?.trim()?.takeIf { it.isNotEmpty() }

    fun roleSummary(maxLen: Int = 72): String = getAgentRoleSummary(this, maxLen)
}

sealed interface PatchField<out T> {
    data object Unchanged : PatchField<Nothing>
    data class Set<T>(val value: T) : PatchField<T>
    data object Clear : PatchField<Nothing>
}

data class AgentProfilePatch(
    val instructions: String? = null,
    val model: PatchField<String> = PatchField.Unchanged,
    val autonomy: String? = null,
    val sendMode: String? = null,
    val runtime: String? = null,
    val enabled: Boolean? = null,
    val dailyTurnBudget: PatchField<Int> = PatchField.Unchanged,
    val allowedTools: PatchField<List<String>> = PatchField.Unchanged,
) {
    fun toJsonString(json: Json = Json): String {
        val obj = buildJsonObject {
            if (instructions != null) put("instructions", JsonPrimitive(instructions))
            when (model) {
                PatchField.Unchanged -> Unit
                PatchField.Clear -> put("model", JsonNull)
                is PatchField.Set -> put("model", JsonPrimitive(model.value))
            }
            if (autonomy != null) put("autonomy", JsonPrimitive(autonomy))
            if (sendMode != null) put("send_mode", JsonPrimitive(sendMode))
            if (runtime != null) put("runtime", JsonPrimitive(runtime))
            if (enabled != null) put("enabled", JsonPrimitive(enabled))
            when (dailyTurnBudget) {
                PatchField.Unchanged -> Unit
                PatchField.Clear -> put("daily_turn_budget", JsonNull)
                is PatchField.Set -> put("daily_turn_budget", JsonPrimitive(dailyTurnBudget.value))
            }
            when (allowedTools) {
                PatchField.Unchanged -> Unit
                PatchField.Clear -> put("allowed_tools", JsonNull)
                is PatchField.Set -> put(
                    "allowed_tools",
                    buildJsonArray { allowedTools.value.forEach { add(JsonPrimitive(it)) } },
                )
            }
        }
        return json.encodeToString(obj)
    }
}

data class AgentCreateRequest(
    val handle: String,
    val displayName: String = "",
    val instructions: String = "",
    val autonomy: String = AgentAutonomy.ON_REQUEST.wireValue,
    val sendMode: String = AgentSendMode.DRAFT.wireValue,
    val runtime: String = AgentRuntime.HOSTED.wireValue,
    val model: String? = null,
) {
    fun toJsonString(json: Json = Json): String {
        val obj = buildJsonObject {
            put("handle", JsonPrimitive(handle.trim()))
            put("display_name", JsonPrimitive(displayName.trim().ifEmpty { handle.trim() }))
            put("instructions", JsonPrimitive(instructions.trim()))
            put("autonomy", JsonPrimitive(autonomy))
            put("send_mode", JsonPrimitive(sendMode))
            put("runtime", JsonPrimitive(runtime))
            model?.trim()?.takeIf { it.isNotEmpty() }?.let { put("model", JsonPrimitive(it)) }
        }
        return json.encodeToString(obj)
    }
}

@Serializable
data class AgentCreateResponse(
    val actor: Actor,
    val token: String,
    val profile: AgentProfile? = null,
)

@Serializable
data class RevokeActorResponse(
    @SerialName("revoked_actor_ids") val revokedActorIds: List<String> = emptyList(),
)

// MARK: - Agent Drafts

@Serializable
data class AgentDraft(
    val id: String,
    @SerialName("workspace_id") val workspaceId: String = "",
    @SerialName("channel_id") val channelId: String,
    @SerialName("thread_root_id") val threadRootId: String? = null,
    @SerialName("agent_actor_id") val agentActorId: String,
    val body: String = "",
    val state: String = "pending", // "pending" | "sending" | "sent" | "edited_sent" | "discarded" | "failed" | "voided"
    @SerialName("delivery_mode") val deliveryMode: String = "awen", // "awen" | "external"
    @SerialName("external_ref") val externalRef: String? = null,
    val internal: Boolean = false,
    val edited: Boolean = false,
    @SerialName("delivery_error") val deliveryError: String? = null,
    @SerialName("void_reason") val voidReason: String? = null,
    @SerialName("sending_timed_out") val sendingTimedOut: Boolean = false,
    @SerialName("resolved_by") val resolvedBy: String? = null,
    @SerialName("resolved_at") val resolvedAt: Long? = null,
    @SerialName("message_id") val messageId: String? = null,
    @SerialName("created_at") val createdAt: Long = 0L,
) {
    val isPending: Boolean get() = state == "pending"
    val isSending: Boolean get() = state == "sending"
    val isFailed: Boolean get() = state == "failed"
    val isVisible: Boolean get() = state == "pending" || state == "sending" || state == "failed"
    val normalizedThreadRootId: String? get() = threadRootId?.takeIf { it.isNotBlank() }

    fun isSendingTimedOut(nowUnix: Long = System.currentTimeMillis() / 1000L): Boolean {
        if (sendingTimedOut) return true
        val resAt = resolvedAt ?: return false
        return isSending && resAt > 0L && nowUnix - resAt >= 60L
    }
}

@Serializable
data class DraftsResponse(
    val drafts: List<AgentDraft> = emptyList(),
)

@Serializable
data class DraftSendResponse(
    val draft: AgentDraft,
    val message: Message? = null,
)

// MARK: - Agent Live Status

@Serializable
data class AgentStatus(
    @SerialName("actor_id") val actorId: String,
    @SerialName("channel_id") val channelId: String,
    @SerialName("thread_root_id") val threadRootId: String? = null,
    val state: String, // "thinking" | "searching" | "replying" | "working" | "idle"
    val detail: String? = null,
    @SerialName("updated_at") val updatedAt: Long = 0L,
    @SerialName("expires_at") val expiresAt: Long? = null,
) {
    val normalizedThreadRootId: String? get() = threadRootId?.takeIf { it.isNotBlank() }
    val statusKey: String get() = "$actorId:$channelId:${normalizedThreadRootId.orEmpty()}"
    val isIdle: Boolean get() = state == AgentStatusState.IDLE.wireValue

    fun isExpired(nowUnix: Long): Boolean {
        val exp = expiresAt ?: return false
        return exp > 0L && exp <= nowUnix
    }

    fun formattedLine(actorDisplayName: String): String =
        formatAgentStatusLine(this, actorDisplayName)
}

@Serializable
data class AgentStatusesResponse(
    val statuses: List<AgentStatus> = emptyList(),
)

// MARK: - Agent Suggestions & Per-Channel Autonomy

@Serializable
data class AgentSuggestion(
    val id: String,
    @SerialName("workspace_id") val workspaceId: String = "",
    @SerialName("channel_id") val channelId: String,
    @SerialName("thread_root_id") val threadRootId: String? = null,
    @SerialName("agent_actor_id") val agentActorId: String,
    val summary: String = "",
    @SerialName("proposed_action") val proposedAction: String = "",
    val state: String = "pending", // "pending" | "accepted" | "dismissed" | "expired"
    @SerialName("resolved_by") val resolvedBy: String? = null,
    @SerialName("resolved_at") val resolvedAt: Long? = null,
    @SerialName("created_at") val createdAt: Long = 0L,
    @SerialName("expires_at") val expiresAt: Long? = null,
) {
    val isPending: Boolean get() = state == "pending"
    val normalizedThreadRootId: String? get() = threadRootId?.takeIf { it.isNotBlank() }
}

@Serializable
data class SuggestionsResponse(
    val suggestions: List<AgentSuggestion> = emptyList(),
)

@Serializable
data class SuggestionAcceptResponse(
    val suggestion: AgentSuggestion,
)

data class AcceptedSuggestionNotice(
    val suggestionId: String,
    val channelId: String,
    val threadRootId: String?,
    val agentActorId: String,
    val summary: String,
    val acceptedAt: Long,
)

@Serializable
data class AgentChannelAutonomy(
    @SerialName("workspace_id") val workspaceId: String = "",
    @SerialName("agent_actor_id") val agentActorId: String,
    @SerialName("channel_id") val channelId: String,
    val autonomy: String,
    @SerialName("updated_by") val updatedBy: String? = null,
    @SerialName("updated_at") val updatedAt: Long = 0L,
)

@Serializable
data class ChannelAutonomyResponse(
    @SerialName("agent_actor_id") val agentActorId: String,
    @SerialName("channel_id") val channelId: String,
    val override: String? = null,
    @SerialName("profile_autonomy") val profileAutonomy: String = AgentAutonomy.ON_REQUEST.wireValue,
    @SerialName("effective_autonomy") val effectiveAutonomy: String = AgentAutonomy.ON_REQUEST.wireValue,
    @SerialName("updated_by") val updatedBy: String? = null,
    @SerialName("updated_at") val updatedAt: Long? = null,
)

@Serializable
data class AgentAutonomyListResponse(
    @SerialName("agent_actor_id") val agentActorId: String,
    @SerialName("profile_autonomy") val profileAutonomy: String = AgentAutonomy.ON_REQUEST.wireValue,
    val overrides: List<AgentChannelAutonomy> = emptyList(),
)

// MARK: - Agent Scheduled Automations

@Serializable
data class AgentAutomation(
    val id: String,
    @SerialName("workspace_id") val workspaceId: String = "",
    @SerialName("agent_actor_id") val agentActorId: String,
    val schedule: String,
    val timezone: String = "UTC",
    @SerialName("channel_id") val channelId: String,
    val prompt: String,
    val enabled: Boolean = true,
    @SerialName("next_run_at") val nextRunAt: Long = 0L,
    @SerialName("last_run_at") val lastRunAt: Long? = null,
    @SerialName("last_result") val lastResult: String? = null,
    @SerialName("created_by") val createdBy: String = "",
    @SerialName("created_at") val createdAt: Long = 0L,
    @SerialName("updated_at") val updatedAt: Long = 0L,
)

@Serializable
data class AutomationsResponse(
    val automations: List<AgentAutomation> = emptyList(),
)

@Serializable
data class AgentAutomationCreate(
    @SerialName("agent_actor_id") val agentActorId: String,
    val schedule: String,
    val timezone: String = "UTC",
    @SerialName("channel_id") val channelId: String,
    val prompt: String,
    val enabled: Boolean = true,
)

data class AgentAutomationPatch(
    val schedule: String? = null,
    val timezone: String? = null,
    val channelId: String? = null,
    val prompt: String? = null,
    val enabled: Boolean? = null,
) {
    fun toJsonString(json: Json = Json): String {
        val obj = buildJsonObject {
            if (schedule != null) put("schedule", JsonPrimitive(schedule))
            if (timezone != null) put("timezone", JsonPrimitive(timezone))
            if (channelId != null) put("channel_id", JsonPrimitive(channelId))
            if (prompt != null) put("prompt", JsonPrimitive(prompt))
            if (enabled != null) put("enabled", JsonPrimitive(enabled))
        }
        return json.encodeToString(obj)
    }
}

@Serializable
data class AutomationRunResponse(
    val automation: AgentAutomation,
    val event: AwenEvent? = null,
)

// MARK: - Pure Formatting & Autocomplete Helpers

fun formatAgentStatusLine(status: AgentStatus, actorDisplayName: String): String {
    val name = actorDisplayName.ifBlank { status.actorId }
    val verb = AgentStatusState.verb(status.state)
    val detail = status.detail?.trim().orEmpty()
    return if (detail.isNotEmpty()) {
        "$name is $verb — $detail"
    } else {
        "$name is $verb…"
    }
}

fun formatTypingLine(
    actorIds: Collection<String>,
    actorsById: Map<String, Actor>,
    labelOverrides: Map<String, String> = emptyMap(),
): String {
    val names = actorIds.map { id ->
        labelOverrides[id]?.trim()?.takeIf { it.isNotEmpty() }
            ?: actorsById[id]?.displayName
            ?: id
    }.distinct()
    return when (names.size) {
        0 -> ""
        1 -> "${names[0]} is typing…"
        2 -> "${names[0]} and ${names[1]} are typing…"
        else -> "${names[0]}, ${names[1]} and ${names.size - 2} more are typing…"
    }
}

fun getAgentRoleSummary(profile: AgentProfile?, maxLen: Int = 72): String {
    if (profile == null) return ""
    val trimmedRole = profile.role?.trim().orEmpty()
    val source = trimmedRole.ifEmpty {
        profile.instructions
            .lineSequence()
            .map { it.trim() }
            .firstOrNull { it.isNotEmpty() }
            .orEmpty()
    }
    if (source.isEmpty()) return ""
    if (source.length <= maxLen) return source
    val cut = (maxLen - 1).coerceAtLeast(1)
    return "${source.take(cut).trimEnd()}…"
}

fun formatApprovalAttribution(approval: MessageApproval, actorsById: Map<String, Actor>): String {
    val approverName = actorsById[approval.approvedBy]?.displayName ?: approval.approvedBy
    return if (approval.edited) {
        "Approved by $approverName (edited)"
    } else {
        "Approved by $approverName"
    }
}

data class MentionQueryMatch(
    val startIndex: Int, // index of '@'
    val query: String,   // text after '@' up to end of input
)

fun extractTrailingMentionQuery(input: String): MentionQueryMatch? {
    if (input.isEmpty()) return null
    val atIdx = input.lastIndexOf('@')
    if (atIdx < 0) return null
    if (atIdx > 0) {
        val prev = input[atIdx - 1]
        if (!prev.isWhitespace() && prev != '(' && prev != '[' && prev != '{') {
            return null
        }
    }
    val tail = input.substring(atIdx + 1)
    if (tail.any { it.isWhitespace() }) return null
    return MentionQueryMatch(startIndex = atIdx, query = tail)
}

fun applyMentionCompletion(input: String, match: MentionQueryMatch, handle: String): String {
    val prefix = input.substring(0, match.startIndex)
    return "$prefix@$handle "
}

fun filterMentionCandidates(
    actors: List<Actor>,
    query: String,
    profilesById: Map<String, AgentProfile> = emptyMap(),
    excludeActorId: String? = null,
    limit: Int = 6,
): List<Actor> {
    val q = query.trim().lowercase()
    return actors
        .asSequence()
        .filter { !it.isRevoked && it.id != excludeActorId }
        .filter { actor ->
            if (q.isEmpty()) {
                true
            } else {
                actor.handle.lowercase().contains(q) ||
                    actor.displayName.lowercase().contains(q) ||
                    (actor.isAgent && getAgentRoleSummary(profilesById[actor.id]).lowercase().contains(q))
            }
        }
        .sortedWith(
            compareByDescending<Actor> { q.isNotEmpty() && it.handle.lowercase().startsWith(q) }
                .thenByDescending { it.isAgent }
                .thenBy { it.displayName.lowercase() },
        )
        .take(limit)
        .toList()
}
