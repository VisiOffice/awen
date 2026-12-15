package app.visioffice.awen.data

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import app.visioffice.awen.MainActivity
import app.visioffice.awen.R
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull

/**
 * Handles silent blind-wake push payloads from UnifiedPush, generic webhooks, or FCM.
 * Push relays only carry { awen_wake: true|"1", workspace_id, channel_id, event_seq } —
 * message text is fetched directly from awen-server over authenticated HTTPS.
 */
data class BlindWakePayload(
    val workspaceId: String,
    val channelId: String,
    val eventSeq: Long,
)

object BlindWakeHandler {
    const val NOTIFICATION_CHANNEL_ID = "awen_messages"
    private const val NOTIFICATION_CHANNEL_NAME = "Awen Messages"
    private val json = Json { ignoreUnknownKeys = true }

    fun parse(data: Map<String, String>): BlindWakePayload? {
        val wakeFlag = data["awen_wake"]?.trim()?.lowercase()
        if (wakeFlag != "1" && wakeFlag != "true") return null
        val wsId = data["workspace_id"]?.takeIf { it.isNotBlank() } ?: return null
        val chId = data["channel_id"]?.takeIf { it.isNotBlank() } ?: return null
        val seq = data["event_seq"]?.toLongOrNull() ?: 0L
        return BlindWakePayload(wsId, chId, seq)
    }

    fun parseJson(rawJson: String): BlindWakePayload? {
        if (rawJson.isBlank()) return null
        val obj = runCatching { json.parseToJsonElement(rawJson) as? JsonObject }.getOrNull()
            ?: return null
        val wakePrim = obj["awen_wake"] as? JsonPrimitive ?: return null
        val isWake = wakePrim.booleanOrNull == true ||
            wakePrim.contentOrNull?.trim()?.lowercase().let { it == "1" || it == "true" }
        if (!isWake) return null

        val wsId = (obj["workspace_id"] as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotBlank() }
            ?: return null
        val chId = (obj["channel_id"] as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotBlank() }
            ?: return null
        val seqPrim = obj["event_seq"] as? JsonPrimitive
        val seq = seqPrim?.longOrNull ?: seqPrim?.contentOrNull?.toLongOrNull() ?: 0L
        return BlindWakePayload(wsId, chId, seq)
    }

    suspend fun registerEndpoint(context: Context, endpoint: String): Boolean {
        val clean = endpoint.trim()
        if (clean.isEmpty()) return false
        val saved = SecureSessionStore(context).load() ?: return false
        val api = AwenApi(saved.serverUrl, saved.deviceToken, saved.activeWorkspaceId)
        return runCatching {
            api.registerPushDevice(clean, blindWake = true)
            true
        }.getOrDefault(false)
    }

    suspend fun fetchLatestMessage(context: Context, wake: BlindWakePayload): Message? {
        val saved = SecureSessionStore(context).load() ?: return null
        val api = AwenApi(saved.serverUrl, saved.deviceToken, wake.workspaceId)
        return runCatching {
            api.listMessages(wake.channelId, limit = 1).messages.lastOrNull()
        }.getOrNull()
    }

    suspend fun handleWake(context: Context, wake: BlindWakePayload): Message? {
        val msg = fetchLatestMessage(context, wake) ?: return null
        if (msg.deletedAt != null) return msg
        postMessageNotification(context, wake, msg)
        return msg
    }

    private fun postMessageNotification(context: Context, wake: BlindWakePayload, msg: Message) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
            if (!granted) return
        }

        val mgr = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return
        val channel = NotificationChannel(
            NOTIFICATION_CHANNEL_ID,
            NOTIFICATION_CHANNEL_NAME,
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = "New Awen messages fetched securely on blind-wake"
        }
        mgr.createNotificationChannel(channel)

        val openIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra("workspace_id", wake.workspaceId)
            putExtra("channel_id", wake.channelId)
        }
        val pending = PendingIntent.getActivity(
            context,
            wake.channelId.hashCode(),
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val preview = when {
            msg.body.isNotBlank() -> msg.body
            msg.attachments.isNotEmpty() -> "Sent ${msg.attachments.first().filename}"
            else -> "New message"
        }

        val notification = NotificationCompat.Builder(context, NOTIFICATION_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle("Awen")
            .setContentText(preview)
            .setStyle(NotificationCompat.BigTextStyle().bigText(preview))
            .setAutoCancel(true)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setContentIntent(pending)
            .build()

        mgr.notify(wake.channelId.hashCode(), notification)
    }
}
