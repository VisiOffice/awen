package app.visioffice.awen

import app.visioffice.awen.data.AwenApi
import app.visioffice.awen.data.BlindWakeHandler
import app.visioffice.awen.data.NativeExchangeResponse
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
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

    @Test
    fun parseBlindWakePayload() {
        val wake = BlindWakeHandler.parse(
            mapOf("awen_wake" to "1", "workspace_id" to "ws_1", "channel_id" to "ch_1", "event_seq" to "42"),
        )
        assertNotNull(wake)
        assertEquals("ws_1", wake?.workspaceId)
        assertEquals("ch_1", wake?.channelId)
        assertEquals(42L, wake?.eventSeq)
        assertNull(BlindWakeHandler.parse(mapOf("other" to "value")))
    }

    @Test
    fun parseBlindWakeJsonPayload() {
        val wakeBool = BlindWakeHandler.parseJson(
            """{"awen_wake":true,"blind_wake":true,"workspace_id":"ws_9","channel_id":"ch_7","event_seq":108}""",
        )
        assertNotNull(wakeBool)
        assertEquals("ws_9", wakeBool?.workspaceId)
        assertEquals("ch_7", wakeBool?.channelId)
        assertEquals(108L, wakeBool?.eventSeq)

        val wakeStr = BlindWakeHandler.parseJson(
            """{"awen_wake":"1","workspace_id":"ws_2","channel_id":"ch_3","event_seq":"55"}""",
        )
        assertNotNull(wakeStr)
        assertEquals("ws_2", wakeStr?.workspaceId)
        assertEquals("ch_3", wakeStr?.channelId)
        assertEquals(55L, wakeStr?.eventSeq)

        assertNull(BlindWakeHandler.parseJson("""{"awen_wake":false,"workspace_id":"ws_1","channel_id":"ch_1"}"""))
        assertNull(BlindWakeHandler.parseJson("not-json"))
    }
}
