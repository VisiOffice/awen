package app.visioffice.awen.data

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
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
    val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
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
    @Serializable private data class MessagesResp(val messages: List<Message> = emptyList())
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

    suspend fun createOrGetDm(wsId: String, participantActorIds: List<String>): Channel {
        @Serializable data class Body(val participant_actor_ids: List<String>)
        val raw = request("POST", "/v1/workspaces/$wsId/dms", json.encodeToString(Body(participantActorIds)), workspaceOverride = wsId)
        return json.decodeFromString(raw)
    }

    suspend fun listMessages(channelId: String, threadRootId: String? = null, limit: Int = 100): List<Message> {
        val q = buildString {
            append("?limit=$limit")
            if (!threadRootId.isNullOrEmpty()) append("&thread_root_id=${URLEncoder.encode(threadRootId, "UTF-8")}")
        }
        val raw = request("GET", "/v1/channels/$channelId/messages$q")
        return json.decodeFromString<MessagesResp>(raw).messages
    }

    suspend fun postMessage(
        channelId: String,
        body: String,
        threadRootId: String = "",
        attachmentIds: List<String> = emptyList(),
    ): Message {
        @Serializable
        data class Body(
            val body: String,
            val thread_root_id: String,
            val client_nonce: String,
            val attachment_ids: List<String>,
        )
        val nonce = "and_${System.currentTimeMillis()}_${UUID.randomUUID().toString().take(8)}"
        val raw = request(
            "POST",
            "/v1/channels/$channelId/messages",
            json.encodeToString(Body(body, threadRootId, nonce, attachmentIds)),
        )
        return json.decodeFromString(raw)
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
