package app.visioffice.awen.data

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.IOException
import java.net.URLEncoder
import java.util.UUID
import java.util.concurrent.TimeUnit

class AwenApiException(val status: Int, message: String) : IOException(message)

class AwenApi(
    baseUrl: String,
    val token: String,
    @Volatile var workspaceId: String? = null,
    val http: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .pingInterval(25, TimeUnit.SECONDS)
        .build(),
) {
    val baseUrl: String = baseUrl.trimEnd('/')
    val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        coerceInputValues = true
    }
    private val jsonType = "application/json; charset=utf-8".toMediaType()

    companion object {
        fun nativeLoginUrl(baseUrl: String, callbackUri: String = "awen://auth/callback"): String {
            val clean = baseUrl.trimEnd('/')
            val enc = URLEncoder.encode(callbackUri, "UTF-8")
            return "$clean/auth/login?client=native&redirect_uri=$enc"
        }
    }

    @Serializable private data class ErrorBody(val error: String? = null)
    @Serializable private data class ActorsResp(val actors: List<Actor> = emptyList())
    @Serializable private data class ChannelsResp(val channels: List<Channel> = emptyList())
    @Serializable private data class SearchResp(val hits: List<SearchHit> = emptyList())
    @Serializable private data class TranscriptsResp(val transcripts: List<JamTranscript> = emptyList())

    suspend fun exchangeNativeCode(code: String, label: String = "Android"): NativeExchangeResponse {
        @Serializable data class Body(val code: String, val platform: String, val label: String)
        val raw = request("POST", "/auth/native/exchange", json.encodeToString(Body(code, "android", label)), authenticated = false)
        return json.decodeFromString(raw)
    }

    suspend fun getMe(wsId: String? = null): MeResponse {
        val raw = request("GET", "/v1/me", workspaceOverride = wsId)
        return json.decodeFromString(raw)
    }

    // Presence, Status & DND
    suspend fun getPresence(workspaceId: String): PresenceResponse {
        val raw = request("GET", "/v1/workspaces/$workspaceId/presence", workspaceOverride = workspaceId)
        return json.decodeFromString(raw)
    }

    suspend fun updateMyStatus(
        statusText: String,
        statusEmoji: String = "",
        workspaceId: String? = null,
    ): Actor {
        @Serializable data class Body(val status_text: String, val status_emoji: String)
        val raw = request(
            "PATCH",
            "/v1/me/status",
            json.encodeToString(Body(statusText, statusEmoji)),
            workspaceOverride = workspaceId,
        )
        return json.decodeFromString(raw)
    }

    suspend fun setDnd(
        dndUntil: Long? = null,
        minutes: Int? = null,
        workspaceId: String? = null,
    ): Actor {
        val fields = mutableListOf<String>()
        if (dndUntil != null) fields.add("\"dnd_until\":$dndUntil")
        if (minutes != null) fields.add("\"minutes\":$minutes")
        val raw = request(
            "PATCH",
            "/v1/me/dnd",
            "{${fields.joinToString(",")}}",
            workspaceOverride = workspaceId,
        )
        return json.decodeFromString(raw)
    }

    suspend fun listActors(wsId: String): List<Actor> {
        val raw = request("GET", "/v1/workspaces/$wsId/actors", workspaceOverride = wsId)
        return json.decodeFromString<ActorsResp>(raw).actors
    }

    suspend fun listChannels(wsId: String): List<Channel> {
        val raw = request("GET", "/v1/workspaces/$wsId/channels", workspaceOverride = wsId)
        return json.decodeFromString<ChannelsResp>(raw).channels
    }

    suspend fun createChannel(wsId: String, name: String, kind: String = "public", topic: String = ""): Channel {
        @Serializable data class Body(val name: String, val kind: String, val topic: String)
        val raw = request("POST", "/v1/workspaces/$wsId/channels", json.encodeToString(Body(name, kind, topic)), workspaceOverride = wsId)
        return json.decodeFromString(raw)
    }

    suspend fun updateChannel(channelId: String, name: String? = null, topic: String? = null, archived: Boolean? = null): Channel {
        val fields = mutableListOf<String>()
        if (name != null) fields.add("\"name\":${json.encodeToString(name)}")
        if (topic != null) fields.add("\"topic\":${json.encodeToString(topic)}")
        if (archived != null) fields.add("\"archived\":$archived")
        val raw = request("PATCH", "/v1/channels/$channelId", "{${fields.joinToString(",")}}")
        return json.decodeFromString(raw)
    }

    suspend fun createOrGetDm(workspaceId: String, participantActorIds: List<String>): Channel {
        @Serializable data class Body(val participant_actor_ids: List<String>)
        val raw = request("POST", "/v1/workspaces/$workspaceId/dms", json.encodeToString(Body(participantActorIds)), workspaceOverride = workspaceId)
        return json.decodeFromString(raw)
    }

    // Channel Details: Pins, Members, Files
    suspend fun listChannelPins(channelId: String): List<ChannelPin> {
        val raw = request("GET", "/v1/channels/$channelId/pins")
        return json.decodeFromString<PinsResponse>(raw).pins
    }

    suspend fun pinMessage(channelId: String, messageId: String): ChannelPin {
        val raw = request("POST", "/v1/channels/$channelId/pins/$messageId", "{}")
        return json.decodeFromString(raw)
    }

    suspend fun unpinMessage(channelId: String, messageId: String) {
        request("DELETE", "/v1/channels/$channelId/pins/$messageId")
    }

    suspend fun listChannelMembers(channelId: String): List<ChannelMemberInfo> {
        val raw = request("GET", "/v1/channels/$channelId/members")
        return json.decodeFromString<ChannelMembersResponse>(raw).members
    }

    suspend fun addChannelMember(channelId: String, actorId: String, role: String = "member") {
        @Serializable data class Body(val actor_id: String, val role: String)
        request("POST", "/v1/channels/$channelId/members", json.encodeToString(Body(actorId, role)))
    }

    suspend fun removeChannelMember(channelId: String, actorId: String) {
        request("DELETE", "/v1/channels/$channelId/members/$actorId")
    }

    suspend fun listChannelFiles(channelId: String): List<Attachment> {
        val raw = request("GET", "/v1/channels/$channelId/files")
        return json.decodeFromString<ChannelFilesResponse>(raw).files
    }

    suspend fun sendTyping(channelId: String, threadRootId: String? = null, label: String? = null) {
        val body = buildJsonObject {
            val cleanRoot = threadRootId?.trim()
            if (!cleanRoot.isNullOrEmpty()) put("thread_root_id", JsonPrimitive(cleanRoot))
            val cleanLabel = label?.trim()
            if (!cleanLabel.isNullOrEmpty()) put("label", JsonPrimitive(cleanLabel))
        }
        request("POST", "/v1/channels/$channelId/typing", json.encodeToString(body))
    }

    // Global Threads, Activity, Bookmarks (Later)
    suspend fun listThreads(workspaceId: String, limit: Int = 30): List<ThreadSummary> {
        val raw = request("GET", "/v1/workspaces/$workspaceId/threads?limit=$limit", workspaceOverride = workspaceId)
        return json.decodeFromString<ThreadsResponse>(raw).threads
    }

    suspend fun listActivity(workspaceId: String, limit: Int = 50): List<ActivityItem> {
        val raw = request("GET", "/v1/workspaces/$workspaceId/activity?limit=$limit", workspaceOverride = workspaceId)
        return json.decodeFromString<ActivityResponse>(raw).items
    }

    suspend fun listBookmarks(workspaceId: String? = null): List<BookmarkItem> {
        val raw = request("GET", "/v1/me/bookmarks", workspaceOverride = workspaceId)
        return json.decodeFromString<BookmarksResponse>(raw).bookmarks
    }

    suspend fun addBookmark(messageId: String, workspaceId: String? = null): BookmarkItem {
        val raw = request("POST", "/v1/me/bookmarks/$messageId", "{}", workspaceOverride = workspaceId)
        return json.decodeFromString(raw)
    }

    suspend fun removeBookmark(messageId: String, workspaceId: String? = null) {
        request("DELETE", "/v1/me/bookmarks/$messageId", workspaceOverride = workspaceId)
    }

    // Starred Channels
    suspend fun listStars(workspaceId: String? = null): StarsResponse {
        val raw = request("GET", "/v1/me/stars", workspaceOverride = workspaceId)
        return json.decodeFromString(raw)
    }

    suspend fun starChannel(channelId: String, workspaceId: String? = null) {
        request("POST", "/v1/me/stars/$channelId", "{}", workspaceOverride = workspaceId)
    }

    suspend fun unstarChannel(channelId: String, workspaceId: String? = null) {
        request("DELETE", "/v1/me/stars/$channelId", workspaceOverride = workspaceId)
    }

    // Messages, Scrollback & Jump-to-Message
    suspend fun listMessages(
        channelId: String,
        threadRootId: String? = null,
        beforeSeq: Long? = null,
        aroundSeq: Long? = null,
        limit: Int = 100,
    ): MessageListResponse {
        val q = buildString {
            append("?limit=$limit")
            if (!threadRootId.isNullOrEmpty()) append("&thread_root_id=${URLEncoder.encode(threadRootId, "UTF-8")}")
            if (beforeSeq != null && beforeSeq > 0L) append("&before_seq=$beforeSeq")
            if (aroundSeq != null && aroundSeq > 0L) append("&around_seq=$aroundSeq")
        }
        val raw = request("GET", "/v1/channels/$channelId/messages$q")
        return json.decodeFromString(raw)
    }

    suspend fun postMessage(
        channelId: String,
        body: String,
        threadRootId: String = "",
        alsoSendToChannel: Boolean = false,
        internal: Boolean = false,
        attachmentIds: List<String> = emptyList(),
    ): Message {
        @Serializable
        data class Body(
            val body: String,
            val thread_root_id: String,
            val also_send_to_channel: Boolean,
            val internal: Boolean = false,
            val client_nonce: String,
            val attachment_ids: List<String>,
        )
        val nonce = "and_${System.currentTimeMillis()}_${UUID.randomUUID().toString().take(8)}"
        val effectiveBroadcast = if (internal) false else alsoSendToChannel
        val raw = request(
            "POST",
            "/v1/channels/$channelId/messages",
            json.encodeToString(Body(body, threadRootId, effectiveBroadcast, internal, nonce, attachmentIds)),
        )
        return json.decodeFromString(raw)
    }

    suspend fun editMessage(messageId: String, body: String): Message {
        @Serializable data class Body(val body: String)
        val raw = request("PATCH", "/v1/messages/$messageId", json.encodeToString(Body(body)))
        return json.decodeFromString(raw)
    }

    suspend fun deleteMessage(messageId: String) {
        request("DELETE", "/v1/messages/$messageId")
    }

    suspend fun dismissUnfurls(messageId: String) {
        request("DELETE", "/v1/messages/$messageId/unfurls")
    }

    suspend fun addReaction(messageId: String, emoji: String): Reaction {
        @Serializable data class Body(val emoji: String)
        val raw = request("POST", "/v1/messages/$messageId/reactions", json.encodeToString(Body(emoji)))
        return json.decodeFromString(raw)
    }

    suspend fun removeReaction(messageId: String, emoji: String) {
        val enc = URLEncoder.encode(emoji, "UTF-8")
        request("DELETE", "/v1/messages/$messageId/reactions/$enc")
    }

    suspend fun markRead(channelId: String, lastReadSeq: Long) {
        @Serializable data class Body(val last_read_seq: Long, val manual_unread: Boolean = false)
        request("POST", "/v1/channels/$channelId/read", json.encodeToString(Body(lastReadSeq)))
    }

    // Notification Preferences
    suspend fun getNotificationPrefs(workspaceId: String? = null): NotificationPrefsResponse {
        val raw = request("GET", "/v1/me/notifications", workspaceOverride = workspaceId)
        return json.decodeFromString(raw)
    }

    suspend fun setChannelNotificationLevel(channelId: String, level: String): ChannelNotifPref {
        @Serializable data class Body(val level: String)
        val raw = request("PUT", "/v1/channels/$channelId/notifications", json.encodeToString(Body(level)))
        return json.decodeFromString(raw)
    }

    // Reminders & Scheduled Messages
    suspend fun listReminders(workspaceId: String? = null): List<Reminder> {
        val raw = request("GET", "/v1/me/reminders", workspaceOverride = workspaceId)
        return json.decodeFromString<RemindersResponse>(raw).reminders
    }

    suspend fun createReminder(
        channelId: String,
        text: String,
        remindAt: Long,
        workspaceId: String? = null,
    ): Reminder {
        @Serializable data class Body(val channel_id: String, val text: String, val remind_at: Long)
        val raw = request(
            "POST",
            "/v1/me/reminders",
            json.encodeToString(Body(channelId, text, remindAt)),
            workspaceOverride = workspaceId,
        )
        return json.decodeFromString(raw)
    }

    suspend fun deleteReminder(reminderId: String, workspaceId: String? = null) {
        request("DELETE", "/v1/me/reminders/$reminderId", workspaceOverride = workspaceId)
    }

    suspend fun listScheduledMessages(workspaceId: String? = null): List<ScheduledMessage> {
        val raw = request("GET", "/v1/me/scheduled", workspaceOverride = workspaceId)
        return json.decodeFromString<ScheduledMessagesResponse>(raw).scheduledMessages
    }

    suspend fun scheduleMessage(
        channelId: String,
        body: String,
        sendAt: Long,
        threadRootId: String = "",
    ): ScheduledMessage {
        @Serializable data class Body(val body: String, val send_at: Long, val thread_root_id: String)
        val raw = request(
            "POST",
            "/v1/channels/$channelId/scheduled",
            json.encodeToString(Body(body, sendAt, threadRootId)),
        )
        return json.decodeFromString(raw)
    }

    suspend fun cancelScheduledMessage(scheduledId: String, workspaceId: String? = null) {
        request("DELETE", "/v1/me/scheduled/$scheduledId", workspaceOverride = workspaceId)
    }

    // Custom Emoji
    suspend fun listEmoji(workspaceId: String): List<CustomEmoji> {
        val raw = request("GET", "/v1/workspaces/$workspaceId/emoji", workspaceOverride = workspaceId)
        return json.decodeFromString<CustomEmojiResponse>(raw).emoji
    }

    suspend fun search(wsId: String, query: String): List<SearchHit> {
        val enc = URLEncoder.encode(query, "UTF-8")
        val raw = request("GET", "/v1/workspaces/$wsId/search?q=$enc", workspaceOverride = wsId)
        return json.decodeFromString<SearchResp>(raw).hits
    }

    suspend fun uploadBytes(channelId: String, filename: String, mimeType: String, bytes: ByteArray): UploadResponse {
        @Serializable data class Body(val filename: String, val mime_type: String, val byte_size: Long)
        val raw = request(
            "POST",
            "/v1/channels/$channelId/uploads",
            json.encodeToString(Body(filename, mimeType, bytes.size.toLong())),
        )
        val presigned = json.decodeFromString<UploadResponse>(raw)
        withContext(Dispatchers.IO) {
            val putReq = Request.Builder()
                .url(presigned.uploadUrl)
                .put(bytes.toRequestBody(mimeType.toMediaType()))
                .build()
            http.newCall(putReq).execute().use { resp ->
                if (!resp.isSuccessful) {
                    throw AwenApiException(resp.code, "R2 upload failed (HTTP ${resp.code})")
                }
            }
        }
        return presigned
    }

    suspend fun getActiveJam(channelId: String): ActiveJamResponse {
        val raw = request("GET", "/v1/channels/$channelId/jams")
        return json.decodeFromString(raw)
    }

    suspend fun startOrJoinJam(channelId: String, title: String = ""): JamJoinResponse {
        @Serializable data class Body(val title: String)
        val raw = request("POST", "/v1/channels/$channelId/jams", json.encodeToString(Body(title)))
        return json.decodeFromString(raw)
    }

    suspend fun endJam(jamId: String): Jam {
        val raw = request("POST", "/v1/jams/$jamId/end", "{}")
        return json.decodeFromString(raw)
    }

    suspend fun listJamTranscripts(jamId: String): List<JamTranscript> {
        val raw = request("GET", "/v1/jams/$jamId/transcripts")
        return json.decodeFromString<TranscriptsResp>(raw).transcripts
    }

    suspend fun registerPushDevice(fcmToken: String, blindWake: Boolean = true) {
        @Serializable data class Body(val platform: String, val device_token: String, val blind_wake: Boolean)
        request("POST", "/v1/me/push-devices", json.encodeToString(Body("fcm", fcmToken, blindWake)))
    }

    // Agents: Create, Revoke, Profiles, Drafts, Suggestions, Autonomy, Statuses, Automations
    suspend fun createAgent(workspaceId: String, payload: AgentCreateRequest): AgentCreateResponse {
        val raw = request(
            "POST",
            "/v1/workspaces/$workspaceId/agents",
            payload.toJsonString(json),
            workspaceOverride = workspaceId,
        )
        return json.decodeFromString(raw)
    }

    suspend fun revokeActor(workspaceId: String, actorId: String): RevokeActorResponse {
        val raw = request(
            "DELETE",
            "/v1/workspaces/$workspaceId/actors/$actorId",
            workspaceOverride = workspaceId,
        )
        return json.decodeFromString(raw)
    }

    suspend fun getAgentProfile(actorId: String, workspaceId: String? = null): AgentProfile {
        val raw = request("GET", "/v1/agents/$actorId/profile", workspaceOverride = workspaceId)
        return json.decodeFromString(raw)
    }

    suspend fun updateAgentProfile(
        actorId: String,
        patch: AgentProfilePatch,
        workspaceId: String? = null,
    ): AgentProfile {
        val raw = request(
            "PATCH",
            "/v1/agents/$actorId/profile",
            patch.toJsonString(json),
            workspaceOverride = workspaceId,
        )
        return json.decodeFromString(raw)
    }

    suspend fun listChannelDrafts(channelId: String): List<AgentDraft> {
        val raw = request("GET", "/v1/channels/$channelId/drafts")
        return json.decodeFromString<DraftsResponse>(raw).drafts
    }

    suspend fun sendDraft(draftId: String, body: String? = null): DraftSendResponse {
        val bodyJson = if (body != null) """{"body":${json.encodeToString(body)}}""" else "{}"
        val raw = request("POST", "/v1/drafts/$draftId/send", bodyJson)
        return json.decodeFromString(raw)
    }

    suspend fun discardDraft(draftId: String): AgentDraft {
        val raw = request("POST", "/v1/drafts/$draftId/discard", "{}")
        return json.decodeFromString(raw)
    }

    suspend fun listChannelSuggestions(channelId: String): List<AgentSuggestion> {
        val raw = request("GET", "/v1/channels/$channelId/suggestions")
        return json.decodeFromString<SuggestionsResponse>(raw).suggestions
    }

    suspend fun acceptSuggestion(suggestionId: String): SuggestionAcceptResponse {
        val raw = request("POST", "/v1/suggestions/$suggestionId/accept", "{}")
        return json.decodeFromString(raw)
    }

    suspend fun dismissSuggestion(suggestionId: String): AgentSuggestion {
        val raw = request("POST", "/v1/suggestions/$suggestionId/dismiss", "{}")
        return json.decodeFromString(raw)
    }

    suspend fun listAgentAutonomy(actorId: String, workspaceId: String? = null): AgentAutonomyListResponse {
        val raw = request("GET", "/v1/agents/$actorId/autonomy", workspaceOverride = workspaceId)
        return json.decodeFromString(raw)
    }

    suspend fun getAgentChannelAutonomy(
        actorId: String,
        channelId: String,
        workspaceId: String? = null,
    ): ChannelAutonomyResponse {
        val raw = request(
            "GET",
            "/v1/agents/$actorId/channels/$channelId/autonomy",
            workspaceOverride = workspaceId,
        )
        return json.decodeFromString(raw)
    }

    suspend fun setAgentChannelAutonomy(
        actorId: String,
        channelId: String,
        autonomy: String?,
        workspaceId: String? = null,
    ): ChannelAutonomyResponse {
        val bodyJson = if (autonomy != null) {
            """{"autonomy":${json.encodeToString(autonomy)}}"""
        } else {
            """{"autonomy":null}"""
        }
        val raw = request(
            "PUT",
            "/v1/agents/$actorId/channels/$channelId/autonomy",
            bodyJson,
            workspaceOverride = workspaceId,
        )
        return json.decodeFromString(raw)
    }

    suspend fun clearAgentChannelAutonomy(
        actorId: String,
        channelId: String,
        workspaceId: String? = null,
    ): ChannelAutonomyResponse {
        val raw = request(
            "DELETE",
            "/v1/agents/$actorId/channels/$channelId/autonomy",
            workspaceOverride = workspaceId,
        )
        return json.decodeFromString(raw)
    }

    suspend fun listChannelAgentStatuses(channelId: String): List<AgentStatus> {
        val raw = request("GET", "/v1/channels/$channelId/agent-statuses")
        return json.decodeFromString<AgentStatusesResponse>(raw).statuses
    }

    suspend fun listAutomations(workspaceId: String, agentActorId: String? = null): List<AgentAutomation> {
        val qs = if (!agentActorId.isNullOrBlank()) {
            "?agent_actor_id=${URLEncoder.encode(agentActorId, "UTF-8")}"
        } else {
            ""
        }
        val raw = request("GET", "/v1/workspaces/$workspaceId/automations$qs", workspaceOverride = workspaceId)
        return json.decodeFromString<AutomationsResponse>(raw).automations
    }

    suspend fun createAutomation(workspaceId: String, payload: AgentAutomationCreate): AgentAutomation {
        val raw = request(
            "POST",
            "/v1/workspaces/$workspaceId/automations",
            json.encodeToString(payload),
            workspaceOverride = workspaceId,
        )
        return json.decodeFromString(raw)
    }

    suspend fun updateAutomation(automationId: String, patch: AgentAutomationPatch): AgentAutomation {
        val raw = request("PATCH", "/v1/automations/$automationId", patch.toJsonString(json))
        return json.decodeFromString(raw)
    }

    suspend fun deleteAutomation(automationId: String) {
        request("DELETE", "/v1/automations/$automationId")
    }

    suspend fun runAutomationNow(automationId: String): AutomationRunResponse {
        val raw = request("POST", "/v1/automations/$automationId/run", "{}")
        return json.decodeFromString(raw)
    }

    private suspend fun request(
        method: String,
        path: String,
        bodyJson: String? = null,
        workspaceOverride: String? = null,
        authenticated: Boolean = true,
    ): String = withContext(Dispatchers.IO) {
        val builder = Request.Builder()
            .url("$baseUrl$path")
            .header("Accept", "application/json")
        if (authenticated && token.isNotEmpty()) {
            builder.header("Authorization", "Bearer $token")
        }
        val ws = workspaceOverride ?: workspaceId
        if (!ws.isNullOrEmpty()) {
            builder.header("X-Awen-Workspace", ws)
        }
        val reqBody = bodyJson?.toRequestBody(jsonType)
        when (method) {
            "GET" -> builder.get()
            "POST" -> builder.post(reqBody ?: "{}".toRequestBody(jsonType))
            "PUT" -> builder.put(reqBody ?: "{}".toRequestBody(jsonType))
            "PATCH" -> builder.patch(reqBody ?: "{}".toRequestBody(jsonType))
            "DELETE" -> if (reqBody != null) builder.delete(reqBody) else builder.delete()
        }
        http.newCall(builder.build()).execute().use { resp ->
            val text = resp.body?.string() ?: ""
            if (!resp.isSuccessful) {
                val msg = runCatching { json.decodeFromString<ErrorBody>(text).error }.getOrNull() ?: text
                throw AwenApiException(resp.code, msg.ifBlank { "HTTP ${resp.code}" })
            }
            text
        }
    }
}
