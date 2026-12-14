package app.visioffice.awen.data

import android.content.Context
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey

data class StoredSession(
    val serverUrl: String,
    val deviceToken: String,
    val deviceTokenId: String? = null,
    val activeWorkspaceId: String? = null,
)

class SecureSessionStore(context: Context) {
    private val masterKey = MasterKey.Builder(context)
        .setKeyScheme(MasterKey.KeyScheme.AES256_GCM)
        .build()

    private val prefs = EncryptedSharedPreferences.create(
        context,
        "awen_secure_session_v1",
        masterKey,
        EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
        EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
    )

    fun load(): StoredSession? {
        val url = prefs.getString("server_url", null) ?: return null
        val tok = prefs.getString("device_token", null) ?: return null
        return StoredSession(
            serverUrl = url,
            deviceToken = tok,
            deviceTokenId = prefs.getString("device_token_id", null),
            activeWorkspaceId = prefs.getString("workspace_id", null),
        )
    }

    fun save(session: StoredSession) {
        prefs.edit()
            .putString("server_url", session.serverUrl)
            .putString("device_token", session.deviceToken)
            .putString("device_token_id", session.deviceTokenId)
            .putString("workspace_id", session.activeWorkspaceId)
            .apply()
    }

    fun clear() {
        prefs.edit().clear().apply()
    }
}
