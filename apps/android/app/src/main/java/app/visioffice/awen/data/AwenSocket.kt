package app.visioffice.awen.data

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import java.net.URLEncoder

enum class SocketStatus { DISCONNECTED, CONNECTING, CONNECTED }

class AwenSocket(
    private val baseUrl: String,
    private val token: String,
    private val workspaceId: String,
    private val scope: CoroutineScope,
    private val http: OkHttpClient = OkHttpClient(),
) {
    companion object {
        private val wsJson = Json {
            ignoreUnknownKeys = true
            coerceInputValues = true
        }

        fun parseFrame(text: String): WsServerFrame? =
            runCatching { wsJson.decodeFromString<WsServerFrame>(text) }.getOrNull()
    }

    private var ws: WebSocket? = null
    private var reconnectJob: Job? = null
    @Volatile private var shouldRun = false
    private val subscribed = mutableSetOf<String>()

    private val _status = MutableStateFlow(SocketStatus.DISCONNECTED)
    val status: StateFlow<SocketStatus> = _status

    private val _frames = MutableSharedFlow<WsServerFrame>(extraBufferCapacity = 128)
    val frames: SharedFlow<WsServerFrame> = _frames

    fun connect(initialChannels: Collection<String> = emptyList()) {
        shouldRun = true
        subscribed.addAll(initialChannels)
        open(backoffMs = 1_000L)
    }

    fun subscribe(channelIds: Collection<String>) {
        subscribed.addAll(channelIds)
        val joined = subscribed.joinToString(",") { "\"$it\"" }
        ws?.send("""{"op":"subscribe","channel_ids":[$joined]}""")
    }

    fun sendTyping(channelId: String, threadRootId: String? = null, label: String? = null) {
        val obj = buildJsonObject {
            put("op", JsonPrimitive("typing"))
            put("channel_id", JsonPrimitive(channelId))
            val cleanRoot = threadRootId?.trim()
            if (!cleanRoot.isNullOrEmpty()) put("thread_root_id", JsonPrimitive(cleanRoot))
            val cleanLabel = label?.trim()
            if (!cleanLabel.isNullOrEmpty()) put("label", JsonPrimitive(cleanLabel))
        }
        ws?.send(wsJson.encodeToString(obj))
    }

    fun close() {
        shouldRun = false
        reconnectJob?.cancel()
        ws?.close(1000, "closed")
        ws = null
        _status.value = SocketStatus.DISCONNECTED
    }

    private fun open(backoffMs: Long) {
        if (!shouldRun) return
        _status.value = SocketStatus.CONNECTING

        val wsScheme = if (baseUrl.startsWith("http://")) {
            baseUrl.replaceFirst("http://", "ws://")
        } else {
            baseUrl.replaceFirst("https://", "wss://")
        }
        val url = "${wsScheme.trimEnd('/')}/v1/ws?workspace_id=${URLEncoder.encode(workspaceId, "UTF-8")}"
        val req = Request.Builder()
            .url(url)
            .apply { if (token.isNotEmpty()) header("Authorization", "Bearer $token") }
            .build()

        ws = http.newWebSocket(req, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                _status.value = SocketStatus.CONNECTED
                if (subscribed.isNotEmpty()) subscribe(emptyList())
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                parseFrame(text)?.let { _frames.tryEmit(it) }
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                scheduleReconnect(backoffMs)
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                scheduleReconnect(backoffMs)
            }
        })
    }

    private fun scheduleReconnect(backoffMs: Long) {
        _status.value = SocketStatus.DISCONNECTED
        if (!shouldRun) return
        reconnectJob?.cancel()
        reconnectJob = scope.launch {
            delay(backoffMs.coerceAtMost(15_000L))
            if (shouldRun) open((backoffMs * 2).coerceAtMost(15_000L))
        }
    }
}
