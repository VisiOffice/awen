package app.visioffice.awen.data

import android.content.Context

/**
 * Handles silent blind-wake push payloads from FCM or UnifiedPush.
 * Push relays only carry { awen_wake: "1", workspace_id, channel_id, event_seq } —
 * message text is fetched directly from awen-server over authenticated HTTPS.
 */
data class BlindWakePayload(
    val workspaceId: String,
    val channelId: String,
    val eventSeq: Long,
)

object BlindWakeHandler {
    fun parse(data: Map<String, String>): BlindWakePayload? {
        if (data["awen_wake"] != "1" && data["awen_wake"] != "true") return null
        val wsId = data["workspace_id"]?.takeIf { it.isNotBlank() } ?: return null
        val chId = data["channel_id"]?.takeIf { it.isNotBlank() } ?: return null
        val seq = data["event_seq"]?.toLongOrNull() ?: 0L
        return BlindWakePayload(wsId, chId, seq)
    }

    suspend fun fetchLatestMessage(context: Context, wake: BlindWakePayload): Message? {
        val saved = SecureSessionStore(context).load() ?: return null
        val api = AwenApi(saved.serverUrl, saved.deviceToken, wake.workspaceId)
        return runCatching {
            api.listMessages(wake.channelId, limit = 1).lastOrNull()
        }.getOrNull()
    }
}
