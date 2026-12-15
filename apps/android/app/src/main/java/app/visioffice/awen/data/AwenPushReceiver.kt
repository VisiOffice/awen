package app.visioffice.awen.data

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

/**
 * Zero-Google push receiver supporting UnifiedPush distributors (ntfy, NextPush, Sunup, etc.)
 * as well as direct generic blind-wake broadcasts (`app.visioffice.awen.ACTION_BLIND_WAKE`).
 *
 * Push relays never receive plaintext message bodies: on wake, this receiver delegates to
 * [BlindWakeHandler] to fetch the latest message directly from `awen-server` over HTTPS
 * and display a local notification.
 */
class AwenPushReceiver : BroadcastReceiver() {

    companion object {
        const val ACTION_UP_NEW_ENDPOINT = "org.unifiedpush.android.connector.NEW_ENDPOINT"
        const val ACTION_UP_MESSAGE = "org.unifiedpush.android.connector.MESSAGE"
        const val ACTION_UP_UNREGISTERED = "org.unifiedpush.android.connector.UNREGISTERED"
        const val ACTION_UP_REGISTRATION_FAILED = "org.unifiedpush.android.connector.REGISTRATION_FAILED"
        const val ACTION_BLIND_WAKE = "app.visioffice.awen.ACTION_BLIND_WAKE"

        const val EXTRA_UP_ENDPOINT = "endpoint"
        const val EXTRA_UP_BYTES_MESSAGE = "bytesMessage"
        const val EXTRA_UP_MESSAGE = "message"
        const val EXTRA_PAYLOAD = "payload"
    }

    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        val appContext = context.applicationContext

        when (action) {
            ACTION_UP_NEW_ENDPOINT -> {
                val endpoint = intent.getStringExtra(EXTRA_UP_ENDPOINT) ?: return
                runAsync {
                    BlindWakeHandler.registerEndpoint(appContext, endpoint)
                }
            }

            ACTION_UP_MESSAGE -> {
                val raw = intent.getByteArrayExtra(EXTRA_UP_BYTES_MESSAGE)?.toString(Charsets.UTF_8)
                    ?: intent.getStringExtra(EXTRA_UP_MESSAGE)
                    ?: return
                val wake = BlindWakeHandler.parseJson(raw) ?: return
                runAsync {
                    BlindWakeHandler.handleWake(appContext, wake)
                }
            }

            ACTION_BLIND_WAKE -> {
                val wake = parseWakeFromIntent(intent) ?: return
                runAsync {
                    BlindWakeHandler.handleWake(appContext, wake)
                }
            }

            ACTION_UP_UNREGISTERED,
            ACTION_UP_REGISTRATION_FAILED -> {
                // Distributor revoked or failed registration; next app launch can re-register.
            }
        }
    }

    private fun parseWakeFromIntent(intent: Intent): BlindWakePayload? {
        intent.getStringExtra(EXTRA_PAYLOAD)?.let { raw ->
            BlindWakeHandler.parseJson(raw)?.let { return it }
        }
        val map = buildMap {
            intent.getStringExtra("awen_wake")?.let { put("awen_wake", it) }
            intent.getStringExtra("workspace_id")?.let { put("workspace_id", it) }
            intent.getStringExtra("channel_id")?.let { put("channel_id", it) }
            intent.getStringExtra("event_seq")?.let { put("event_seq", it) }
        }
        return BlindWakeHandler.parse(map)
    }

    private fun runAsync(block: suspend () -> Unit) {
        val pending = goAsync()
        CoroutineScope(SupervisorJob() + Dispatchers.IO).launch {
            try {
                block()
            } finally {
                pending.finish()
            }
        }
    }
}
