package app.visioffice.awen.data

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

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
data class Message(
    val id: String,
    val seq: Long = 0,
    @SerialName("workspace_id") val workspaceId: String,
    @SerialName("channel_id") val channelId: String,
    @SerialName("thread_root_id") val threadRootId: String? = null,
    @SerialName("author_id") val authorId: String,
    val body: String = "",
    @SerialName("client_nonce") val clientNonce: String? = null,
    @SerialName("reply_count") val replyCount: Int = 0,
    @SerialName("edited_at") val editedAt: Long? = null,
    @SerialName("deleted_at") val deletedAt: Long? = null,
    val attachments: List<Attachment> = emptyList(),
    val reactions: List<Reaction> = emptyList(),
    @SerialName("created_at") val createdAt: Long = 0,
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
    val snippet: String,
    val label: String? = null,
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
data class WsServerFrame(
    val op: String,
    val seq: Long? = null,
    val event: AwenEvent? = null,
    val type: String? = null,
    @SerialName("channel_id") val channelId: String? = null,
    @SerialName("actor_id") val actorId: String? = null,
    val error: String? = null,
)
