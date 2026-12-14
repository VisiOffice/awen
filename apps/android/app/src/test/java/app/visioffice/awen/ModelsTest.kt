package app.visioffice.awen

import app.visioffice.awen.data.AwenApi
import app.visioffice.awen.data.NativeExchangeResponse
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ModelsTest {
    private val json = Json { ignoreUnknownKeys = true }

    @Test
    fun nativeLoginUrlContainsNativeClientParam() {
        val url = AwenApi.nativeLoginUrl("https://chat.visioffice.app")
        assertTrue(url.contains("/auth/login"))
        assertTrue(url.contains("client=native"))
    }

    @Test
    fun decodeNativeExchangeResponse() {
        val raw = """
            {
              "device_token": "awen_dev_xyz789",
              "device_token_id": "dtok_02",
              "user": { "id": "usr_2", "email": "ryan@example.com", "display_name": "Ryan" },
              "workspaces": [
                { "id": "ws_1", "slug": "westholme-park", "name": "Westholme Park", "role": "owner", "created_at": 1700000000 }
              ]
            }
        """.trimIndent()
        val parsed = json.decodeFromString<NativeExchangeResponse>(raw)
        assertEquals("awen_dev_xyz789", parsed.deviceToken)
        assertEquals("westholme-park", parsed.workspaces.first().slug)
    }
}
