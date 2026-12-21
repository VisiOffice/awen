package app.visioffice.awen.data

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull

@Serializable
data class Workspace(
    val id: String,
    val slug: String,
    val name: String,
    @SerialName("external_org_id") val externalOrgId: String? = null,
    val role: String? = null,
    @SerialName("storage_limit_bytes") val storageLimitBytes: Long? = null,
    @SerialName("session_max_age") val sessionMaxAge: Long? = null,
    @SerialName("created_at") val createdAt: Long = 0,
)

@Serializable
data class AwenUser(
    val id: String,
    val issuer: String? = null,
    val subject: String? = null,
    val email: String? = null,
    @SerialName("display_name") val displayName: String? = null,
    @SerialName("entitlement_plan") val entitlementPlan: String? = null,
)

@Serializable
data class Actor(
    val id: String,
    @SerialName("workspace_id") val workspaceId: String,
    @SerialName("user_id") val userId: String? = null,
    val kind: String,
    val handle: String,
    @SerialName("display_name") val displayName: String,
    @SerialName("avatar_url") val avatarUrl: String? = null,
    @SerialName("owner_actor_id") val ownerActorId: String? = null,
    val status: String = "active",
    @SerialName("status_text") val statusText: String? = null,
    @SerialName("status_emoji") val statusEmoji: String? = null,
    @SerialName("dnd_until") val dndUntil: Long? = null,
    @SerialName("created_at") val createdAt: Long = 0,
) {
    val isAgent: Boolean get() = kind == "agent"
    val isRevoked: Boolean get() = status == "revoked"
}

@Serializable
data class Channel(
    val id: String,
    @SerialName("workspace_id") val workspaceId: String,
    val kind: String,
    val name: String,
    val topic: String = "",
    @SerialName("dm_key") val dmKey: String? = null,
    @SerialName("unread_count") val unreadCount: Int = 0,
    @SerialName("last_message_seq") val lastMessageSeq: Long = 0,
    @SerialName("created_by") val createdBy: String = "",
    @SerialName("archived_at") val archivedAt: Long? = null,
    @SerialName("created_at") val createdAt: Long = 0,
) {
    val isDM: Boolean get() = kind == "dm" || kind == "group_dm"
    val isPrivate: Boolean get() = kind == "private"
}

@Serializable
data class Attachment(
    val id: String,
    @SerialName("workspace_id") val workspaceId: String,
    @SerialName("channel_id") val channelId: String,
    @SerialName("message_id") val messageId: String? = null,
    @SerialName("uploader_id") val uploaderId: String,
    @SerialName("object_key") val objectKey: String,
    val filename: String,
    @SerialName("mime_type") val mimeType: String,
    @SerialName("byte_size") val byteSize: Long,
    val width: Int? = null,
    val height: Int? = null,
    @SerialName("download_url") val downloadUrl: String? = null,
    @SerialName("created_at") val createdAt: Long = 0,
) {
    val isImage: Boolean get() = mimeType.startsWith("image/")
}

@Serializable
data class Reaction(
    @SerialName("message_id") val messageId: String,
    @SerialName("actor_id") val actorId: String,
    val emoji: String,
    @SerialName("created_at") val createdAt: Long = 0,
)

@Serializable
data class LinkUnfurl(
    val url: String,
    val title: String? = null,
    val description: String? = null,
    @SerialName("site_name") val siteName: String? = null,
    @SerialName("image_url") val imageUrl: String? = null,
)

@Serializable
data class ExternalThread(
    val app: String,
    val channel: String,
    val label: String,
    val state: String, // "waiting" | "active" | "resolved"
    val url: String? = null,
) {
    val safeUrl: String?
        get() {
            val trimmed = url?.trim().orEmpty()
            val lower = trimmed.lowercase()
            return if ((lower.startsWith("http://") || lower.startsWith("https://")) && !trimmed.any { it.isWhitespace() }) {
                trimmed
            } else {
                null
            }
        }

    val stateDisplayLabel: String
        get() = when (state) {
            "waiting" -> "Waiting"
            "active" -> "Active"
            "resolved" -> "Resolved"
            else -> state.replaceFirstChar { it.uppercase() }
        }
}

@Serializable
data class Message(
    val id: String,
    val seq: Long = 0,
    @SerialName("workspace_id") val workspaceId: String,
    @SerialName("channel_id") val channelId: String,
    @SerialName("thread_root_id") val threadRootId: String? = null,
    @SerialName("also_send_to_channel") val alsoSendToChannel: Boolean = false,
    @SerialName("author_id") val authorId: String,
    val body: String = "",
    @SerialName("client_nonce") val clientNonce: String? = null,
    @SerialName("reply_count") val replyCount: Int = 0,
    @SerialName("last_reply_at") val lastReplyAt: Long? = null,
    @SerialName("thread_participant_ids") val threadParticipantIds: List<String> = emptyList(),
    @SerialName("edited_at") val editedAt: Long? = null,
    @SerialName("deleted_at") val deletedAt: Long? = null,
    val attachments: List<Attachment> = emptyList(),
    val reactions: List<Reaction> = emptyList(),
    val unfurls: List<LinkUnfurl> = emptyList(),
    val approval: MessageApproval? = null,
    val proactive: Boolean = false,
    @SerialName("external_thread") val externalThread: ExternalThread? = null,
    val internal: Boolean = false,
    @SerialName("created_at") val createdAt: Long = 0,
)

@Serializable
data class ChannelPin(
    @SerialName("workspace_id") val workspaceId: String,
    @SerialName("channel_id") val channelId: String,
    @SerialName("message_id") val messageId: String,
    @SerialName("pinned_by") val pinnedBy: String,
    @SerialName("pinned_at") val pinnedAt: Long = 0,
    val message: Message,
)

@Serializable
data class ChannelMemberInfo(
    val actor: Actor,
    val role: String = "member",
    @SerialName("joined_at") val joinedAt: Long = 0,
)

@Serializable
data class ThreadSummary(
    val root: Message,
    @SerialName("channel_id") val channelId: String,
    @SerialName("channel_name") val channelName: String,
    @SerialName("channel_kind") val channelKind: String,
    @SerialName("recent_replies") val recentReplies: List<Message> = emptyList(),
    val unread: Boolean = false,
)

@Serializable
data class ActivityItem(
    val id: String,
    val kind: String,
    @SerialName("channel_id") val channelId: String,
    @SerialName("channel_name") val channelName: String,
    @SerialName("channel_kind") val channelKind: String,
    @SerialName("actor_id") val actorId: String,
    val emoji: String? = null,
    val message: Message,
    @SerialName("created_at") val createdAt: Long = 0,
)

@Serializable
data class BookmarkItem(
    @SerialName("message_id") val messageId: String,
    @SerialName("channel_id") val channelId: String,
    @SerialName("channel_name") val channelName: String,
    @SerialName("channel_kind") val channelKind: String,
    @SerialName("created_at") val createdAt: Long = 0,
    val message: Message,
)

@Serializable
data class ChannelNotifPref(
    @SerialName("channel_id") val channelId: String,
    val level: String,
    @SerialName("updated_at") val updatedAt: Long = 0,
)

@Serializable
data class NotificationPrefsResponse(
    @SerialName("dnd_until") val dndUntil: Long = 0,
    val channels: List<ChannelNotifPref> = emptyList(),
)

@Serializable
data class Reminder(
    val id: String,
    @SerialName("workspace_id") val workspaceId: String,
    @SerialName("channel_id") val channelId: String,
    @SerialName("actor_id") val actorId: String,
    val text: String,
    @SerialName("remind_at") val remindAt: Long = 0,
    @SerialName("delivered_at") val deliveredAt: Long? = null,
    @SerialName("created_at") val createdAt: Long = 0,
)

@Serializable
data class ScheduledMessage(
    val id: String,
    @SerialName("workspace_id") val workspaceId: String,
    @SerialName("channel_id") val channelId: String,
    @SerialName("thread_root_id") val threadRootId: String? = null,
    @SerialName("author_id") val authorId: String,
    val body: String,
    @SerialName("send_at") val sendAt: Long = 0,
    @SerialName("sent_at") val sentAt: Long? = null,
    @SerialName("canceled_at") val canceledAt: Long? = null,
    @SerialName("created_at") val createdAt: Long = 0,
)

@Serializable
data class CustomEmoji(
    val id: String,
    @SerialName("workspace_id") val workspaceId: String,
    val shortcode: String,
    @SerialName("object_key") val objectKey: String? = null,
    @SerialName("image_url") val imageUrl: String = "",
    @SerialName("created_by") val createdBy: String = "",
    @SerialName("created_at") val createdAt: Long = 0,
)

@Serializable
data class PresenceResponse(
    @SerialName("online_actor_ids") val onlineActorIds: List<String> = emptyList(),
    @SerialName("paused_agent_ids") val pausedAgentIds: List<String> = emptyList(),
    @SerialName("agent_clients") val agentClients: Map<String, String> = emptyMap(),
)

@Serializable
data class StarsResponse(
    @SerialName("channel_ids") val channelIds: List<String> = emptyList(),
)

@Serializable
data class MessageListResponse(
    val messages: List<Message> = emptyList(),
    @SerialName("has_more") val hasMore: Boolean = false,
)

@Serializable
data class PinsResponse(
    val pins: List<ChannelPin> = emptyList(),
)

@Serializable
data class ChannelMembersResponse(
    val members: List<ChannelMemberInfo> = emptyList(),
)

@Serializable
data class ChannelFilesResponse(
    val files: List<Attachment> = emptyList(),
)

@Serializable
data class ThreadsResponse(
    val threads: List<ThreadSummary> = emptyList(),
)

@Serializable
data class ActivityResponse(
    val items: List<ActivityItem> = emptyList(),
)

@Serializable
data class BookmarksResponse(
    val bookmarks: List<BookmarkItem> = emptyList(),
)

@Serializable
data class RemindersResponse(
    val reminders: List<Reminder> = emptyList(),
)

@Serializable
data class ScheduledMessagesResponse(
    @SerialName("scheduled_messages") val scheduledMessages: List<ScheduledMessage> = emptyList(),
)

@Serializable
data class CustomEmojiResponse(
    val emoji: List<CustomEmoji> = emptyList(),
)

@Serializable
data class Jam(
    val id: String,
    @SerialName("workspace_id") val workspaceId: String,
    @SerialName("channel_id") val channelId: String,
    val title: String,
    @SerialName("livekit_room") val livekitRoom: String,
    @SerialName("started_by") val startedBy: String,
    @SerialName("started_at") val startedAt: Long = 0,
    @SerialName("ended_at") val endedAt: Long? = null,
    val transcribing: Boolean = false,
    @SerialName("listening_agent_ids") val listeningAgentIds: List<String> = emptyList(),
)

@Serializable
data class JamTranscript(
    val id: String,
    @SerialName("jam_id") val jamId: String,
    @SerialName("channel_id") val channelId: String,
    @SerialName("speaker_actor_id") val speakerActorId: String? = null,
    @SerialName("speaker_label") val speakerLabel: String,
    val text: String,
    @SerialName("start_ms") val startMs: Long = 0,
    @SerialName("end_ms") val endMs: Long = 0,
    @SerialName("is_final") val isFinal: Boolean = true,
    @SerialName("created_at") val createdAt: Long = 0,
)

@Serializable
data class AwenEvent(
    val seq: Long = 0,
    val id: String,
    @SerialName("workspace_id") val workspaceId: String,
    @SerialName("channel_id") val channelId: String? = null,
    @SerialName("actor_id") val actorId: String,
    val type: String,
    @SerialName("payload_json") val payloadJson: String,
    @SerialName("created_at") val createdAt: Long = 0,
)

@Serializable
data class SearchHit(
    val source: String,
    val id: String,
    @SerialName("channel_id") val channelId: String,
    @SerialName("actor_id") val actorId: String? = null,
    val snippet: String,
    val label: String? = null,
    val seq: Long = 0,
    @SerialName("created_at") val createdAt: Long = 0,
)

@Serializable
data class NativeExchangeResponse(
    @SerialName("device_token") val deviceToken: String,
    @SerialName("device_token_id") val deviceTokenId: String,
    val user: AwenUser,
    val workspaces: List<Workspace> = emptyList(),
)

@Serializable
data class MeResponse(
    val actor: Actor,
    val workspace: Workspace,
    val workspaces: List<Workspace> = emptyList(),
)

@Serializable
data class UploadResponse(
    val attachment: Attachment,
    @SerialName("upload_url") val uploadUrl: String,
    @SerialName("download_url") val downloadUrl: String,
)

@Serializable
data class ActiveJamResponse(
    val active: Boolean,
    val jam: Jam? = null,
)

@Serializable
data class JamJoinResponse(
    val jam: Jam,
    @SerialName("livekit_url") val livekitUrl: String,
    val token: String,
)

@Serializable
data class PresencePayload(
    @SerialName("actor_id") val actorId: String? = null,
    val online: Boolean? = null,
)

data class JamTranscribingUpdate(
    val jamId: String,
    val channelId: String,
    val transcribing: Boolean,
    val listeningAgentIds: List<String>,
    val jam: Jam? = null,
)

private val framePayloadJson = Json {
    ignoreUnknownKeys = true
    coerceInputValues = true
}

@Serializable
data class WsServerFrame(
    val op: String,
    val seq: Long? = null,
    val event: AwenEvent? = null,
    val type: String? = null,
    @SerialName("workspace_id") val workspaceId: String? = null,
    @SerialName("channel_id") val channelId: String? = null,
    @SerialName("thread_root_id") val threadRootId: String? = null,
    @SerialName("actor_id") val actorId: String? = null,
    val label: String? = null,
    @SerialName("latest_seq") val latestSeq: Long? = null,
    val online: Boolean? = null,
    val state: String? = null,
    val detail: String? = null,
    @SerialName("client_name") val clientName: String? = null,
    @SerialName("jam_id") val jamId: String? = null,
    val transcribing: Boolean? = null,
    @SerialName("listening_agent_ids") val listeningAgentIds: List<String>? = null,
    val payload: JsonObject? = null,
    val ts: Long? = null,
    val error: String? = null,
) {
    val resolvedPresenceActorId: String?
        get() = payload?.get("actor_id")?.jsonPrimitive?.contentOrNull ?: actorId

    val resolvedPresenceOnline: Boolean?
        get() = payload?.get("online")?.jsonPrimitive?.booleanOrNull ?: online

    val resolvedAgentStatus: AgentStatus?
        get() {
            if (type != "agent.status") return null
            payload?.let { p ->
                runCatching { framePayloadJson.decodeFromJsonElement<AgentStatus>(p) }
                    .getOrNull()
                    ?.let { return it }
            }
            val aid = actorId?.takeIf { it.isNotBlank() } ?: return null
            val cid = channelId?.takeIf { it.isNotBlank() } ?: return null
            val st = state?.takeIf { it.isNotBlank() } ?: return null
            return AgentStatus(
                actorId = aid,
                channelId = cid,
                threadRootId = threadRootId?.takeIf { it.isNotBlank() },
                state = st,
                detail = detail?.takeIf { it.isNotBlank() },
                updatedAt = ts ?: 0L,
                expiresAt = payload?.get("expires_at")?.jsonPrimitive?.longOrNull,
            )
        }

    val resolvedAgentClientActorId: String?
        get() = payload?.get("actor_id")?.jsonPrimitive?.contentOrNull ?: actorId

    val resolvedAgentClientName: String?
        get() = payload?.get("client_name")?.jsonPrimitive?.contentOrNull ?: clientName

    val resolvedJamTranscribing: JamTranscribingUpdate?
        get() {
            if (type != "jam.transcribing") return null
            val parsedJam = payload?.let {
                runCatching { framePayloadJson.decodeFromJsonElement<Jam>(it) }.getOrNull()
            }
            val jid = jamId?.takeIf { it.isNotBlank() } ?: parsedJam?.id ?: return null
            val cid = channelId?.takeIf { it.isNotBlank() } ?: parsedJam?.channelId ?: return null
            val isTranscribing = transcribing
                ?: payload?.get("transcribing")?.jsonPrimitive?.booleanOrNull
                ?: parsedJam?.transcribing
                ?: false
            val listeners = listeningAgentIds
                ?: runCatching {
                    payload?.get("listening_agent_ids")?.jsonArray?.mapNotNull { it.jsonPrimitive.contentOrNull }
                }.getOrNull()
                ?: parsedJam?.listeningAgentIds
                ?: emptyList()
            return JamTranscribingUpdate(
                jamId = jid,
                channelId = cid,
                transcribing = isTranscribing,
                listeningAgentIds = listeners,
                jam = parsedJam,
            )
        }
}
