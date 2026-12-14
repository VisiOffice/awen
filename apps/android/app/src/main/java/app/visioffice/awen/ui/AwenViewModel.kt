package app.visioffice.awen.ui

import android.app.Application
import android.net.Uri
import android.os.Build
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import app.visioffice.awen.data.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

data class AwenUiState(
    val serverUrl: String = "https://chat.visioffice.app",
    val isSignedIn: Boolean = false,
    val isBusy: Boolean = false,
    val error: String? = null,
    val me: Actor? = null,
    val workspaces: List<Workspace> = emptyList(),
    val activeWorkspace: Workspace? = null,
    val actors: List<Actor> = emptyList(),
    val channels: List<Channel> = emptyList(),
    val activeChannelId: String? = null,
    val messagesByChannel: Map<String, List<Message>> = emptyMap(),
    val reactionsByMessage: Map<String, List<Reaction>> = emptyMap(),
    val unreadByChannel: Map<String, Int> = emptyMap(),
    val activeJamByChannel: Map<String, Jam> = emptyMap(),
    val joinedJam: JamJoinResponse? = null,
    val jamTranscripts: List<JamTranscript> = emptyList(),
    val socketStatus: SocketStatus = SocketStatus.DISCONNECTED,
) {
    val activeChannel: Channel? get() = channels.firstOrNull { it.id == activeChannelId }
    val activeMessages: List<Message> get() = activeChannelId?.let { messagesByChannel[it] }.orEmpty()
    val actorsById: Map<String, Actor> get() = actors.associateBy { it.id }
}

class AwenViewModel(app: Application) : AndroidViewModel(app) {
    private val store = SecureSessionStore(app)
    private val json = Json { ignoreUnknownKeys = true }

    private val _state = MutableStateFlow(AwenUiState())
    val state: StateFlow<AwenUiState> = _state.asStateFlow()

    private var api: AwenApi? = null
    private var socket: AwenSocket? = null

    init {
        val saved = store.load()
        if (saved != null) {
            api = AwenApi(saved.serverUrl, saved.deviceToken, saved.activeWorkspaceId)
            _state.update { it.copy(serverUrl = saved.serverUrl, isSignedIn = true) }
            loadWorkspace(saved.activeWorkspaceId)
        }
    }

    fun setServerUrl(url: String) {
        _state.update { it.copy(serverUrl = url) }
    }

    fun nativeLoginUrl(): String = AwenApi.nativeLoginUrl(_state.value.serverUrl)

    fun handleAuthCallback(uri: Uri?) {
        if (uri == null || uri.scheme != "awen") return
        val code = uri.getQueryParameter("code") ?: return
        val baseUrl = _state.value.serverUrl.trim()
        viewModelScope.launch {
            _state.update { it.copy(isBusy = true, error = null) }
            runCatching {
                val tempApi = AwenApi(baseUrl, "")
                val exchanged = tempApi.exchangeNativeCode(code, label = "${Build.MANUFACTURER} ${Build.MODEL}".trim())
                val firstWs = exchanged.workspaces.firstOrNull()?.id
                store.save(StoredSession(baseUrl, exchanged.deviceToken, exchanged.deviceTokenId, firstWs))
                api = AwenApi(baseUrl, exchanged.deviceToken, firstWs)
                _state.update {
                    it.copy(isSignedIn = true, isBusy = false, workspaces = exchanged.workspaces)
                }
                loadWorkspace(firstWs)
            }.onFailure { err ->
                _state.update { it.copy(isBusy = false, error = err.message ?: "Sign-in failed") }
            }
        }
    }

    fun signInWithToken(token: String) {
        val clean = token.trim()
        val baseUrl = _state.value.serverUrl.trim()
        if (clean.isEmpty() || baseUrl.isEmpty()) return
        store.save(StoredSession(baseUrl, clean))
        api = AwenApi(baseUrl, clean)
        _state.update { it.copy(isSignedIn = true, error = null) }
        loadWorkspace(null)
    }

    fun switchWorkspace(ws: Workspace) {
        val cur = store.load()
        if (cur != null) store.save(cur.copy(activeWorkspaceId = ws.id))
        api?.workspaceId = ws.id
        _state.update { it.copy(activeChannelId = null, joinedJam = null) }
        loadWorkspace(ws.id)
    }

    private fun loadWorkspace(workspaceId: String?) {
        val client = api ?: return
        viewModelScope.launch {
            runCatching {
                val meRes = client.getMe(workspaceId)
                client.workspaceId = meRes.workspace.id
                val actors = client.listActors(meRes.workspace.id)
                val channels = client.listChannels(meRes.workspace.id).sortedBy { it.name }
                val unread = channels.filter { it.unreadCount > 0 }.associate { it.id to it.unreadCount }

                _state.update {
                    it.copy(
                        me = meRes.actor,
                        activeWorkspace = meRes.workspace,
                        workspaces = meRes.workspaces.ifEmpty { listOf(meRes.workspace) },
                        actors = actors,
                        channels = channels,
                        unreadByChannel = unread,
                        error = null,
                    )
                }

                val first = channels.firstOrNull { it.name == "general" } ?: channels.firstOrNull()
                if (first != null) selectChannel(first.id)
                connectSocket(meRes.workspace.id, channels.map { it.id })
            }.onFailure { err ->
                _state.update { it.copy(error = err.message) }
            }
        }
    }

    fun selectChannel(channelId: String) {
        val client = api ?: return
        _state.update {
            it.copy(
                activeChannelId = channelId,
                unreadByChannel = it.unreadByChannel - channelId,
            )
        }
        viewModelScope.launch {
            runCatching {
                val msgs = client.listMessages(channelId)
                val jamRes = client.getActiveJam(channelId)
                _state.update { st ->
                    val nextRx = st.reactionsByMessage.toMutableMap()
                    msgs.forEach { m -> if (m.reactions.isNotEmpty()) nextRx[m.id] = m.reactions }
                    val nextJams = st.activeJamByChannel.toMutableMap()
                    if (jamRes.active && jamRes.jam != null) nextJams[channelId] = jamRes.jam
                    else nextJams.remove(channelId)
                    st.copy(
                        messagesByChannel = st.messagesByChannel + (channelId to msgs),
                        reactionsByMessage = nextRx,
                        activeJamByChannel = nextJams,
                    )
                }
                msgs.lastOrNull()?.seq?.takeIf { it > 0 }?.let { seq ->
                    runCatching { client.markRead(channelId, seq) }
                }
            }
        }
    }

    fun sendMessage(text: String, attachmentIds: List<String> = emptyList()) {
        val client = api ?: return
        val ch = _state.value.activeChannel ?: return
        val trimmed = text.trim()
        if (trimmed.isEmpty() && attachmentIds.isEmpty()) return

        viewModelScope.launch {
            if (trimmed.startsWith("/") && attachmentIds.isEmpty() && handleSlash(trimmed, ch)) return@launch
            runCatching {
                val created = client.postMessage(ch.id, trimmed, attachmentIds = attachmentIds)
                appendMessage(created)
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    private suspend fun handleSlash(raw: String, ch: Channel): Boolean {
        val client = api ?: return false
        val parts = raw.removePrefix("/").split(" ", limit = 2)
        val cmd = parts[0].lowercase()
        val arg = parts.getOrNull(1)?.trim().orEmpty()
        return when (cmd) {
            "shrug" -> {
                val body = if (arg.isEmpty()) "¯\\_(ツ)_/¯" else "$arg ¯\\_(ツ)_/¯"
                appendMessage(client.postMessage(ch.id, body))
                true
            }
            "me" -> {
                if (arg.isNotEmpty()) appendMessage(client.postMessage(ch.id, "*$arg*"))
                true
            }
            "topic" -> {
                if (arg.isNotEmpty()) {
                    val updated = client.updateChannel(ch.id, topic = if (arg.equals("clear", true)) "" else arg)
                    _state.update { st -> st.copy(channels = st.channels.map { if (it.id == updated.id) updated else it }) }
                }
                true
            }
            "jam" -> {
                startOrJoinJam(arg)
                true
            }
            else -> false
        }
    }

    fun toggleReaction(messageId: String, emoji: String) {
        val client = api ?: return
        val myId = _state.value.me?.id ?: return
        val mine = _state.value.reactionsByMessage[messageId].orEmpty().any { it.actorId == myId && it.emoji == emoji }
        viewModelScope.launch {
            runCatching {
                if (mine) client.removeReaction(messageId, emoji) else client.addReaction(messageId, emoji)
            }
        }
    }

    fun openDm(actor: Actor) {
        val client = api ?: return
        val ws = _state.value.activeWorkspace ?: return
        if (actor.id == _state.value.me?.id) return
        viewModelScope.launch {
            runCatching {
                val dm = client.createOrGetDm(ws.id, listOf(actor.id))
                _state.update { st ->
                    val next = if (st.channels.any { it.id == dm.id }) st.channels else st.channels + dm
                    st.copy(channels = next)
                }
                selectChannel(dm.id)
            }
        }
    }

    fun createChannel(name: String, isPrivate: Boolean, topic: String) {
        val client = api ?: return
        val ws = _state.value.activeWorkspace ?: return
        viewModelScope.launch {
            runCatching {
                val ch = client.createChannel(ws.id, name.lowercase().replace(" ", "-"), if (isPrivate) "private" else "public", topic)
                _state.update { st -> st.copy(channels = if (st.channels.any { it.id == ch.id }) st.channels else st.channels + ch) }
                selectChannel(ch.id)
            }
        }
    }

    fun startOrJoinJam(title: String = "") {
        val client = api ?: return
        val ch = _state.value.activeChannel ?: return
        viewModelScope.launch {
            runCatching {
                val res = client.startOrJoinJam(ch.id, title.ifBlank { "${ch.name} Jam" })
                val trs = runCatching { client.listJamTranscripts(res.jam.id) }.getOrDefault(emptyList())
                _state.update {
                    it.copy(
                        joinedJam = res,
                        activeJamByChannel = it.activeJamByChannel + (ch.id to res.jam),
                        jamTranscripts = trs,
                    )
                }
            }
        }
    }

    fun leaveJam() {
        _state.update { it.copy(joinedJam = null) }
    }

    fun endJam() {
        val client = api ?: return
        val jam = _state.value.joinedJam?.jam ?: return
        viewModelScope.launch {
            runCatching { client.endJam(jam.id) }
            _state.update { it.copy(joinedJam = null, activeJamByChannel = it.activeJamByChannel - jam.channelId) }
        }
    }

    suspend fun search(query: String): List<SearchHit> {
        val client = api ?: return emptyList()
        val ws = _state.value.activeWorkspace ?: return emptyList()
        return runCatching { client.search(ws.id, query) }.getOrDefault(emptyList())
    }

    suspend fun listReplies(rootId: String): List<Message> {
        val client = api ?: return emptyList()
        val cid = _state.value.activeChannelId ?: return emptyList()
        return runCatching { client.listMessages(cid, threadRootId = rootId) }.getOrDefault(emptyList())
    }

    suspend fun sendReply(rootId: String, body: String): Message? {
        val client = api ?: return null
        val cid = _state.value.activeChannelId ?: return null
        return runCatching { client.postMessage(cid, body, threadRootId = rootId) }.getOrNull()
    }

    fun registerFcmToken(fcmToken: String) {
        val client = api ?: return
        viewModelScope.launch { runCatching { client.registerPushDevice(fcmToken, blindWake = true) } }
    }

    fun signOut() {
        socket?.close()
        socket = null
        store.clear()
        api = null
        _state.value = AwenUiState(serverUrl = _state.value.serverUrl)
    }

    private fun connectSocket(workspaceId: String, channelIds: List<String>) {
        socket?.close()
        val client = api ?: return
        val s = AwenSocket(client.baseUrl, client.token, workspaceId, viewModelScope)
        socket = s
        viewModelScope.launch {
            s.status.collect { st -> _state.update { it.copy(socketStatus = st) } }
        }
        viewModelScope.launch {
            s.frames.collect { frame -> handleFrame(frame) }
        }
        s.connect(channelIds)
    }

    private fun handleFrame(frame: WsServerFrame) {
        if (frame.op != "event") return
        val evt = frame.event ?: return
        when (evt.type) {
            "channel.created" -> runCatching { json.decodeFromString<Channel>(evt.payloadJson) }.onSuccess { ch ->
                _state.update { st ->
                    if (st.channels.any { it.id == ch.id }) st else st.copy(channels = st.channels + ch)
                }
                socket?.subscribe(listOf(ch.id))
            }
            "channel.updated" -> runCatching { json.decodeFromString<Channel>(evt.payloadJson) }.onSuccess { ch ->
                _state.update { st ->
                    if ((ch.archivedAt ?: 0L) > 0L) {
                        val rem = st.channels.filterNot { it.id == ch.id }
                        st.copy(channels = rem, activeChannelId = if (st.activeChannelId == ch.id) rem.firstOrNull()?.id else st.activeChannelId)
                    } else {
                        st.copy(channels = st.channels.map { if (it.id == ch.id) ch else it })
                    }
                }
            }
            "message.created" -> runCatching { json.decodeFromString<Message>(evt.payloadJson) }.onSuccess { msg ->
                if (msg.threadRootId.isNullOrEmpty()) {
                    appendMessage(msg)
                    val activeId = _state.value.activeChannelId
                    if (msg.channelId == activeId) {
                        viewModelScope.launch { runCatching { api?.markRead(msg.channelId, msg.seq) } }
                    } else if (msg.authorId != _state.value.me?.id) {
                        _state.update { st ->
                            val cur = st.unreadByChannel[msg.channelId] ?: 0
                            st.copy(unreadByChannel = st.unreadByChannel + (msg.channelId to cur + 1))
                        }
                    }
                }
            }
            "message.updated" -> runCatching { json.decodeFromString<Message>(evt.payloadJson) }.onSuccess { msg ->
                _state.update { st ->
                    val list = st.messagesByChannel[msg.channelId].orEmpty().map { if (it.id == msg.id) msg else it }
                    st.copy(messagesByChannel = st.messagesByChannel + (msg.channelId to list))
                }
            }
            "message.deleted" -> {
                @Serializable data class Del(val message_id: String, val channel_id: String)
                runCatching { json.decodeFromString<Del>(evt.payloadJson) }.onSuccess { d ->
                    _state.update { st ->
                        val list = st.messagesByChannel[d.channel_id].orEmpty().filterNot { it.id == d.message_id }
                        st.copy(messagesByChannel = st.messagesByChannel + (d.channel_id to list))
                    }
                }
            }
            "reaction.added" -> runCatching { json.decodeFromString<Reaction>(evt.payloadJson) }.onSuccess { rx ->
                _state.update { st ->
                    val cur = st.reactionsByMessage[rx.messageId].orEmpty()
                    if (cur.any { it.actorId == rx.actorId && it.emoji == rx.emoji }) st
                    else st.copy(reactionsByMessage = st.reactionsByMessage + (rx.messageId to cur + rx))
                }
            }
            "reaction.removed" -> runCatching { json.decodeFromString<Reaction>(evt.payloadJson) }.onSuccess { rx ->
                _state.update { st ->
                    val cur = st.reactionsByMessage[rx.messageId].orEmpty().filterNot { it.actorId == rx.actorId && it.emoji == rx.emoji }
                    st.copy(reactionsByMessage = st.reactionsByMessage + (rx.messageId to cur))
                }
            }
            "jam.started" -> runCatching { json.decodeFromString<Jam>(evt.payloadJson) }.onSuccess { jam ->
                _state.update { st -> st.copy(activeJamByChannel = st.activeJamByChannel + (jam.channelId to jam)) }
            }
            "jam.ended" -> runCatching { json.decodeFromString<Jam>(evt.payloadJson) }.onSuccess { jam ->
                _state.update { st ->
                    st.copy(
                        activeJamByChannel = st.activeJamByChannel - jam.channelId,
                        joinedJam = if (st.joinedJam?.jam?.id == jam.id) null else st.joinedJam,
                    )
                }
            }
            "jam.transcript" -> runCatching { json.decodeFromString<JamTranscript>(evt.payloadJson) }.onSuccess { tr ->
                _state.update { st ->
                    if (st.joinedJam?.jam?.id != tr.jamId || st.jamTranscripts.any { it.id == tr.id }) st
                    else st.copy(jamTranscripts = st.jamTranscripts + tr)
                }
            }
        }
    }

    private fun appendMessage(msg: Message) {
        _state.update { st ->
            val cur = st.messagesByChannel[msg.channelId].orEmpty()
            if (cur.any { it.id == msg.id }) st
            else st.copy(messagesByChannel = st.messagesByChannel + (msg.channelId to cur + msg))
        }
    }

    override fun onCleared() {
        socket?.close()
        super.onCleared()
    }
}
