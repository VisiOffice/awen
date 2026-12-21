package app.visioffice.awen.ui

import android.app.Application
import android.net.Uri
import android.os.Build
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import app.visioffice.awen.data.*
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

data class AwenUiState(
    val serverUrl: String = "https://chat.visioffice.app",
    val isSignedIn: Boolean = false,
    val isBusy: Boolean = false,
    val error: String? = null,
    val statusMessage: String? = null,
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
    // v0.2.0 / v0.3.0 parity state
    val onlineActorIds: Set<String> = emptySet(),
    val starredChannelIds: Set<String> = emptySet(),
    val notifPrefsByChannel: Map<String, String> = emptyMap(),
    val dndUntil: Long = 0L,
    val bookmarkedMessageIds: Set<String> = emptySet(),
    val bookmarks: List<BookmarkItem> = emptyList(),
    val activityItems: List<ActivityItem> = emptyList(),
    val threads: List<ThreadSummary> = emptyList(),
    val reminders: List<Reminder> = emptyList(),
    val scheduledMessages: List<ScheduledMessage> = emptyList(),
    val customEmoji: List<CustomEmoji> = emptyList(),
    val channelPins: List<ChannelPin> = emptyList(),
    val channelMembers: List<ChannelMemberInfo> = emptyList(),
    val channelFiles: List<Attachment> = emptyList(),
    val hasMoreMessages: Boolean = false,
    val isLoadingOlderMessages: Boolean = false,
    val highlightedMessageId: String? = null,
    val lightboxAttachment: Attachment? = null,
    val forwardingMessage: Message? = null,
    val composerDraft: String = "",
    val triggeredReminders: List<Reminder> = emptyList(),
    // Agent teammates state (issue #59)
    val agentState: AgentWorkspaceState = AgentWorkspaceState(),
    val typingByChannel: Map<String, Map<String, String>> = emptyMap(),
    val typingByThread: Map<String, Map<String, String>> = emptyMap(),
    val inspectedAgent: Actor? = null,
) {
    val activeChannel: Channel? get() = channels.firstOrNull { it.id == activeChannelId }
    val activeMessages: List<Message> get() = activeChannelId?.let { messagesByChannel[it] }.orEmpty()
    val actorsById: Map<String, Actor> get() = actors.associateBy { it.id }
    val isDndActive: Boolean get() = dndUntil > System.currentTimeMillis() / 1000L
    val activeChannelNotifLevel: String get() = activeChannelId?.let { notifPrefsByChannel[it] } ?: "all"
    val activeChannelPinnedIds: Set<String> get() = channelPins.map { it.messageId }.toSet()
    val canResolveDrafts: Boolean get() = AgentStateReducer.canResolveDrafts(me)
    val activeChannelDrafts: List<AgentDraft>
        get() = activeChannelId?.let { agentState.pendingDraftsForChannel(it) }.orEmpty()
    val activeChannelSuggestions: List<AgentSuggestion>
        get() = activeChannelId?.let { agentState.pendingSuggestionsForChannel(it) }.orEmpty()
    val activeChannelAgentStatuses: List<AgentStatus>
        get() = activeChannelId?.let { agentState.activeStatusesFor(it, threadRootId = null) }.orEmpty()
    val activeChannelTypingLabels: Map<String, String>
        get() = activeChannelId?.let { typingByChannel[it] }.orEmpty()
    val activeChannelTypingActorIds: Set<String>
        get() = activeChannelTypingLabels.keys
    fun threadTypingLabels(threadRootId: String): Map<String, String> =
        typingByThread[threadRootId].orEmpty()
    val activeChannelAcceptedSuggestions: List<AcceptedSuggestionNotice>
        get() = activeChannelId?.let { agentState.acceptedSuggestionsFor(it, threadRootId = null) }.orEmpty()

    fun canManageAgent(agent: Actor): Boolean =
        AgentStateReducer.canManageAgent(agent, me, activeWorkspace)
}

data class AgentCreationOutcome(
    val response: AgentCreateResponse,
    val addedChannelNames: List<String>,
    val channelWarnings: List<String>,
)

class AwenViewModel(app: Application) : AndroidViewModel(app) {
    private val store = SecureSessionStore(app)
    private val json = Json {
        ignoreUnknownKeys = true
        coerceInputValues = true
    }

    private val _state = MutableStateFlow(AwenUiState())
    val state: StateFlow<AwenUiState> = _state.asStateFlow()

    private var api: AwenApi? = null
    private var socket: AwenSocket? = null
    private val agentStatusExpiryJobs = mutableMapOf<String, Job>()
    private val typingExpiryJobs = mutableMapOf<String, Job>()
    private var agentProfilePrefetchJob: Job? = null
    private val lastTypingSentByScopeMs = mutableMapOf<String, Long>()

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

    fun setComposerDraft(text: String) {
        _state.update { it.copy(composerDraft = text) }
        val cid = _state.value.activeChannelId
        if (text.isNotBlank() && !text.trimStart().startsWith("/") && cid != null) {
            notifyTyping(cid, threadRootId = null)
        }
    }

    fun notifyThreadTyping(channelId: String, threadRootId: String) {
        if (channelId.isNotBlank() && threadRootId.isNotBlank()) {
            notifyTyping(channelId, threadRootId = threadRootId)
        }
    }

    private fun notifyTyping(channelId: String, threadRootId: String?) {
        val cleanRoot = threadRootId?.takeIf { it.isNotBlank() }
        val scopeKey = "$channelId:${cleanRoot.orEmpty()}"
        val now = System.currentTimeMillis()
        val last = lastTypingSentByScopeMs[scopeKey] ?: 0L
        if (now - last >= 3_000L) {
            lastTypingSentByScopeMs[scopeKey] = now
            socket?.sendTyping(channelId, cleanRoot)
        }
    }

    fun inspectAgent(actor: Actor?) {
        _state.update { it.copy(inspectedAgent = actor) }
    }

    fun showStatusNotice(message: String) {
        _state.update { it.copy(statusMessage = message) }
    }

    fun clearStatusMessage() {
        _state.update { it.copy(statusMessage = null) }
    }

    fun clearError() {
        _state.update { it.copy(error = null) }
    }

    fun dismissTriggeredReminder(id: String) {
        _state.update { st -> st.copy(triggeredReminders = st.triggeredReminders.filterNot { it.id == id }) }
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
        cancelAgentBackgroundJobs()
        _state.update {
            it.copy(
                activeChannelId = null,
                joinedJam = null,
                channelPins = emptyList(),
                channelMembers = emptyList(),
                channelFiles = emptyList(),
                highlightedMessageId = null,
                hasMoreMessages = false,
                agentState = AgentWorkspaceState(),
                typingByChannel = emptyMap(),
                typingByThread = emptyMap(),
                inspectedAgent = null,
            )
        }
        loadWorkspace(ws.id)
    }

    private fun loadWorkspace(workspaceId: String?) {
        val client = api ?: return
        viewModelScope.launch {
            runCatching {
                val meRes = client.getMe(workspaceId)
                val wsId = meRes.workspace.id
                client.workspaceId = wsId

                val actorsDef = async { client.listActors(wsId) }
                val channelsDef = async { client.listChannels(wsId).sortedBy { it.name } }
                val presenceDef = async { runCatching { client.getPresence(wsId) }.getOrNull() }
                val starsDef = async { runCatching { client.listStars(wsId) }.getOrNull() }
                val notifDef = async { runCatching { client.getNotificationPrefs(wsId) }.getOrNull() }
                val bookmarksDef = async { runCatching { client.listBookmarks(wsId) }.getOrNull() }
                val remindersDef = async { runCatching { client.listReminders(wsId) }.getOrNull() }
                val scheduledDef = async { runCatching { client.listScheduledMessages(wsId) }.getOrNull() }
                val emojiDef = async { runCatching { client.listEmoji(wsId) }.getOrNull() }
                val threadsDef = async { runCatching { client.listThreads(wsId) }.getOrNull() }
                val activityDef = async { runCatching { client.listActivity(wsId) }.getOrNull() }

                val actors = actorsDef.await()
                val channels = channelsDef.await()
                val unread = channels.filter { it.unreadCount > 0 }.associate { it.id to it.unreadCount }

                val presenceRes = presenceDef.await()
                val onlineSet = presenceRes?.onlineActorIds.orEmpty().toMutableSet()
                onlineSet.add(meRes.actor.id)
                val pausedIds = presenceRes?.pausedAgentIds.orEmpty()
                val agentClients = presenceRes?.agentClients.orEmpty()
                val stars = starsDef.await()?.channelIds.orEmpty().toSet()
                val notifRes = notifDef.await()
                val notifMap = notifRes?.channels.orEmpty().associate { it.channelId to it.level }
                val dndUntil = notifRes?.dndUntil ?: (meRes.actor.dndUntil ?: 0L)
                val bookmarks = bookmarksDef.await().orEmpty()
                val reminders = remindersDef.await().orEmpty()
                val scheduled = scheduledDef.await().orEmpty()
                val customEmoji = emojiDef.await().orEmpty()
                val threads = threadsDef.await().orEmpty()
                val activity = activityDef.await().orEmpty()

                _state.update {
                    it.copy(
                        me = meRes.actor,
                        activeWorkspace = meRes.workspace,
                        workspaces = meRes.workspaces.ifEmpty { listOf(meRes.workspace) },
                        actors = actors,
                        channels = channels,
                        unreadByChannel = unread,
                        onlineActorIds = onlineSet,
                        starredChannelIds = stars,
                        notifPrefsByChannel = notifMap,
                        dndUntil = dndUntil,
                        bookmarks = bookmarks,
                        bookmarkedMessageIds = bookmarks.map { b -> b.messageId }.toSet(),
                        reminders = reminders,
                        scheduledMessages = scheduled,
                        customEmoji = customEmoji,
                        threads = threads,
                        activityItems = activity,
                        agentState = AgentStateReducer.applyPresence(it.agentState, pausedIds, agentClients),
                        error = null,
                    )
                }

                prefetchAgentProfiles(actors, wsId)
                val first = channels.firstOrNull { it.name == "general" } ?: channels.firstOrNull()
                if (first != null) selectChannel(first.id)
                connectSocket(wsId, channels.map { it.id })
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
                highlightedMessageId = null,
                isLoadingOlderMessages = false,
                channelPins = emptyList(),
                channelMembers = emptyList(),
                channelFiles = emptyList(),
            )
        }
        viewModelScope.launch {
            runCatching {
                val msgDef = async { client.listMessages(channelId) }
                val jamDef = async { runCatching { client.getActiveJam(channelId) }.getOrNull() }
                val pinsDef = async { runCatching { client.listChannelPins(channelId) }.getOrDefault(emptyList()) }
                val draftsDef = async { runCatching { client.listChannelDrafts(channelId) }.getOrDefault(emptyList()) }
                val suggestionsDef = async { runCatching { client.listChannelSuggestions(channelId) }.getOrDefault(emptyList()) }
                val statusesDef = async { runCatching { client.listChannelAgentStatuses(channelId) }.getOrDefault(emptyList()) }

                val msgRes = msgDef.await()
                val msgs = msgRes.messages
                val jamRes = jamDef.await()
                val pins = pinsDef.await()
                val drafts = draftsDef.await()
                val suggestions = suggestionsDef.await()
                val statuses = statusesDef.await()
                val nowUnix = System.currentTimeMillis() / 1000L

                var applied = false
                _state.update { st ->
                    if (st.activeChannelId != channelId) {
                        applied = false
                        return@update st
                    }
                    applied = true
                    val nextRx = st.reactionsByMessage.toMutableMap()
                    msgs.forEach { m -> if (m.reactions.isNotEmpty()) nextRx[m.id] = m.reactions }
                    val nextJams = st.activeJamByChannel.toMutableMap()
                    if (jamRes?.active == true && jamRes.jam != null) nextJams[channelId] = jamRes.jam
                    else nextJams.remove(channelId)
                    var nextAgents = AgentStateReducer.replaceChannelDrafts(st.agentState, channelId, drafts)
                    nextAgents = AgentStateReducer.replaceChannelSuggestions(nextAgents, channelId, suggestions)
                    nextAgents = AgentStateReducer.replaceChannelStatuses(nextAgents, channelId, statuses, nowUnix)
                    st.copy(
                        messagesByChannel = st.messagesByChannel + (channelId to msgs),
                        reactionsByMessage = nextRx,
                        activeJamByChannel = nextJams,
                        channelPins = pins,
                        hasMoreMessages = msgRes.hasMore,
                        agentState = nextAgents,
                    )
                }
                if (applied) {
                    scheduleStatusTimersForChannel(channelId, statuses)
                    msgs.lastOrNull()?.seq?.takeIf { it > 0 }?.let { seq ->
                        runCatching { client.markRead(channelId, seq) }
                    }
                }
            }
        }
    }

    fun loadOlderMessages() {
        val client = api ?: return
        val cid = _state.value.activeChannelId ?: return
        val cur = _state.value.messagesByChannel[cid].orEmpty()
        if (_state.value.isLoadingOlderMessages || !_state.value.hasMoreMessages || cur.isEmpty()) return
        val oldestSeq = cur.minOfOrNull { it.seq }?.takeIf { it > 0L } ?: return

        _state.update { it.copy(isLoadingOlderMessages = true) }
        viewModelScope.launch {
            runCatching {
                val res = client.listMessages(cid, beforeSeq = oldestSeq, limit = 50)
                _state.update { st ->
                    val existing = st.messagesByChannel[cid].orEmpty()
                    val existingIds = existing.map { it.id }.toSet()
                    val prepended = res.messages.filterNot { it.id in existingIds }
                    val nextRx = st.reactionsByMessage.toMutableMap()
                    prepended.forEach { m -> if (m.reactions.isNotEmpty()) nextRx[m.id] = m.reactions }
                    st.copy(
                        messagesByChannel = st.messagesByChannel + (cid to (prepended + existing)),
                        reactionsByMessage = nextRx,
                        hasMoreMessages = res.hasMore && prepended.isNotEmpty(),
                        isLoadingOlderMessages = false,
                    )
                }
            }.onFailure { err ->
                _state.update { it.copy(isLoadingOlderMessages = false, error = err.message) }
            }
        }
    }

    fun jumpToMessage(channelId: String, seq: Long, messageId: String) {
        val client = api ?: return
        _state.update {
            it.copy(
                activeChannelId = channelId,
                unreadByChannel = it.unreadByChannel - channelId,
                highlightedMessageId = messageId,
                isLoadingOlderMessages = false,
            )
        }
        viewModelScope.launch {
            runCatching {
                val msgRes = if (seq > 0L) {
                    client.listMessages(channelId, aroundSeq = seq, limit = 60)
                } else {
                    client.listMessages(channelId, limit = 100)
                }
                val msgs = msgRes.messages
                val pins = runCatching { client.listChannelPins(channelId) }.getOrDefault(emptyList())
                val jamRes = runCatching { client.getActiveJam(channelId) }.getOrNull()
                val drafts = runCatching { client.listChannelDrafts(channelId) }.getOrDefault(emptyList())
                val suggestions = runCatching { client.listChannelSuggestions(channelId) }.getOrDefault(emptyList())
                val statuses = runCatching { client.listChannelAgentStatuses(channelId) }.getOrDefault(emptyList())
                val nowUnix = System.currentTimeMillis() / 1000L
                var applied = false
                _state.update { st ->
                    if (st.activeChannelId != channelId) {
                        applied = false
                        return@update st
                    }
                    applied = true
                    val nextRx = st.reactionsByMessage.toMutableMap()
                    msgs.forEach { m -> if (m.reactions.isNotEmpty()) nextRx[m.id] = m.reactions }
                    val nextJams = st.activeJamByChannel.toMutableMap()
                    if (jamRes?.active == true && jamRes.jam != null) nextJams[channelId] = jamRes.jam
                    else nextJams.remove(channelId)
                    var nextAgents = AgentStateReducer.replaceChannelDrafts(st.agentState, channelId, drafts)
                    nextAgents = AgentStateReducer.replaceChannelSuggestions(nextAgents, channelId, suggestions)
                    nextAgents = AgentStateReducer.replaceChannelStatuses(nextAgents, channelId, statuses, nowUnix)
                    st.copy(
                        messagesByChannel = st.messagesByChannel + (channelId to msgs),
                        reactionsByMessage = nextRx,
                        activeJamByChannel = nextJams,
                        channelPins = pins,
                        hasMoreMessages = msgRes.hasMore,
                        highlightedMessageId = messageId,
                        agentState = nextAgents,
                    )
                }
                if (applied) {
                    scheduleStatusTimersForChannel(channelId, statuses)
                }
                delay(4_000L)
                _state.update { st ->
                    if (st.highlightedMessageId == messageId) st.copy(highlightedMessageId = null) else st
                }
            }.onFailure { err ->
                _state.update { it.copy(error = err.message) }
            }
        }
    }

    fun quoteReply(message: Message) {
        val author = _state.value.actorsById[message.authorId]
        val authorLabel = author?.let { "@${it.handle}" } ?: message.authorId
        val quotedBody = message.body.trim().lines().take(3).joinToString("\n") { "> $it" }
        val snippet = if (quotedBody.isNotBlank()) "> $authorLabel:\n$quotedBody\n\n" else "> $authorLabel\n\n"
        _state.update { st ->
            val nextDraft = if (st.composerDraft.isBlank()) snippet else "${st.composerDraft.trimEnd()}\n$snippet"
            st.copy(composerDraft = nextDraft)
        }
    }

    fun openLightbox(attachment: Attachment?) {
        _state.update { it.copy(lightboxAttachment = attachment) }
    }

    fun openForwardDialog(message: Message?) {
        _state.update { it.copy(forwardingMessage = message) }
    }

    fun forwardMessage(message: Message, targetChannelId: String, note: String = "") {
        val client = api ?: return
        val author = _state.value.actorsById[message.authorId]
        val srcChannel = _state.value.channels.firstOrNull { it.id == message.channelId }
        val header = buildString {
            append("_Forwarded from ")
            append(author?.displayName ?: message.authorId)
            if (srcChannel != null) {
                append(if (srcChannel.isDM) " in ${srcChannel.name}" else " in #${srcChannel.name}")
            }
            append("_")
        }
        val quoted = message.body.trim().lines().joinToString("\n") { "> $it" }
        val payload = buildString {
            if (note.isNotBlank()) {
                append(note.trim())
                append("\n\n")
            }
            append(header)
            if (quoted.isNotBlank()) {
                append("\n")
                append(quoted)
            }
        }
        viewModelScope.launch {
            runCatching {
                val created = client.postMessage(targetChannelId, payload)
                appendMessage(created)
                val targetName = _state.value.channels.firstOrNull { it.id == targetChannelId }?.name ?: "channel"
                _state.update { it.copy(forwardingMessage = null, statusMessage = "Forwarded to #$targetName") }
            }.onFailure { err ->
                _state.update { it.copy(forwardingMessage = null, error = err.message) }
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
        val wsId = _state.value.activeWorkspace?.id
        val parsed = SlashCommandParser.parse(raw) ?: return false
        return runCatching {
            when (parsed) {
                is SlashCommand.ClearStatus -> {
                    val updated = client.updateMyStatus("", "", wsId)
                    applyActorUpdate(updated)
                    _state.update { it.copy(statusMessage = "Status cleared") }
                    true
                }
                is SlashCommand.SetStatus -> {
                    val updated = client.updateMyStatus(parsed.text, parsed.emoji, wsId)
                    applyActorUpdate(updated)
                    val label = listOf(parsed.emoji, parsed.text).filter { it.isNotBlank() }.joinToString(" ")
                    _state.update { it.copy(statusMessage = "Status updated: $label") }
                    true
                }
                is SlashCommand.SetDnd -> {
                    val updated = if (parsed.minutes <= 0) {
                        client.setDnd(dndUntil = 0L, workspaceId = wsId)
                    } else {
                        client.setDnd(minutes = parsed.minutes, workspaceId = wsId)
                    }
                    applyActorUpdate(updated)
                    _state.update {
                        it.copy(
                            dndUntil = updated.dndUntil ?: 0L,
                            statusMessage = if (parsed.minutes <= 0) "Do Not Disturb turned off" else "Do Not Disturb set for ${parsed.minutes}m",
                        )
                    }
                    true
                }
                is SlashCommand.Remind -> {
                    val remindAt = (System.currentTimeMillis() / 1000L) + parsed.durationSeconds
                    val created = client.createReminder(ch.id, parsed.text, remindAt, wsId)
                    _state.update { st ->
                        st.copy(
                            reminders = (st.reminders + created).sortedBy { it.remindAt },
                            statusMessage = "Reminder set: ${parsed.text}",
                        )
                    }
                    true
                }
                is SlashCommand.OpenDm -> {
                    val workspaceId = wsId ?: return@runCatching false
                    val myId = _state.value.me?.id
                    val matchedIds = parsed.handles.mapNotNull { handle ->
                        _state.value.actors.firstOrNull {
                            it.handle.equals(handle, ignoreCase = true) && !it.isRevoked && it.id != myId
                        }?.id
                    }.distinct()
                    if (matchedIds.isEmpty()) {
                        _state.update { it.copy(error = "No matching members found for /dm") }
                        return@runCatching true
                    }
                    val dm = client.createOrGetDm(workspaceId, matchedIds)
                    _state.update { st ->
                        val next = if (st.channels.any { it.id == dm.id }) st.channels else st.channels + dm
                        st.copy(channels = next)
                    }
                    socket?.subscribe(listOf(dm.id))
                    selectChannel(dm.id)
                    true
                }
                is SlashCommand.Shrug -> {
                    val body = if (parsed.text.isEmpty()) "¯\\_(ツ)_/¯" else "${parsed.text} ¯\\_(ツ)_/¯"
                    appendMessage(client.postMessage(ch.id, body))
                    true
                }
                is SlashCommand.Me -> {
                    appendMessage(client.postMessage(ch.id, "*${parsed.text}*"))
                    true
                }
                is SlashCommand.Topic -> {
                    val updated = client.updateChannel(
                        ch.id,
                        topic = if (parsed.text.equals("clear", true)) "" else parsed.text,
                    )
                    _state.update { st -> st.copy(channels = st.channels.map { if (it.id == updated.id) updated else it }) }
                    true
                }
                is SlashCommand.Jam -> {
                    startOrJoinJam(parsed.title)
                    true
                }
            }
        }.onFailure { err ->
            _state.update { it.copy(error = err.message ?: "Slash command failed") }
        }.getOrDefault(true)
    }

    fun editMessage(messageId: String, newBody: String) {
        val client = api ?: return
        val clean = newBody.trim()
        if (clean.isEmpty()) return
        viewModelScope.launch {
            runCatching {
                val updated = client.editMessage(messageId, clean)
                _state.update { st ->
                    val list = st.messagesByChannel[updated.channelId].orEmpty().map {
                        if (it.id == updated.id) updated else it
                    }
                    st.copy(messagesByChannel = st.messagesByChannel + (updated.channelId to list))
                }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    fun deleteMessage(messageId: String) {
        val client = api ?: return
        val activeId = _state.value.activeChannelId
        viewModelScope.launch {
            runCatching {
                client.deleteMessage(messageId)
                _state.update { st ->
                    val nextMsgs = if (activeId != null) {
                        val list = st.messagesByChannel[activeId].orEmpty().filterNot { it.id == messageId }
                        st.messagesByChannel + (activeId to list)
                    } else {
                        st.messagesByChannel
                    }
                    st.copy(
                        messagesByChannel = nextMsgs,
                        channelPins = st.channelPins.filterNot { it.messageId == messageId },
                        bookmarks = st.bookmarks.filterNot { it.messageId == messageId },
                        bookmarkedMessageIds = st.bookmarkedMessageIds - messageId,
                    )
                }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    fun dismissUnfurls(messageId: String) {
        val client = api ?: return
        viewModelScope.launch {
            runCatching {
                client.dismissUnfurls(messageId)
                _state.update { st ->
                    val cid = st.activeChannelId ?: return@update st
                    val list = st.messagesByChannel[cid].orEmpty().map { m ->
                        if (m.id == messageId) m.copy(unfurls = emptyList()) else m
                    }
                    st.copy(messagesByChannel = st.messagesByChannel + (cid to list))
                }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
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

    // Status & DND
    fun updateStatus(statusText: String, statusEmoji: String) {
        val client = api ?: return
        val wsId = _state.value.activeWorkspace?.id
        viewModelScope.launch {
            runCatching {
                val updated = client.updateMyStatus(statusText.trim(), statusEmoji.trim(), wsId)
                applyActorUpdate(updated)
                _state.update { it.copy(statusMessage = if (statusText.isBlank() && statusEmoji.isBlank()) "Status cleared" else "Status updated") }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    fun setDnd(minutes: Int) {
        val client = api ?: return
        val wsId = _state.value.activeWorkspace?.id
        viewModelScope.launch {
            runCatching {
                val updated = if (minutes <= 0) {
                    client.setDnd(dndUntil = 0L, workspaceId = wsId)
                } else {
                    client.setDnd(minutes = minutes, workspaceId = wsId)
                }
                applyActorUpdate(updated)
                _state.update {
                    it.copy(
                        dndUntil = updated.dndUntil ?: 0L,
                        statusMessage = if (minutes <= 0) "Do Not Disturb off" else "Do Not Disturb enabled for ${minutes}m",
                    )
                }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    // Starred channels
    fun toggleStarChannel(channelId: String) {
        val client = api ?: return
        val wsId = _state.value.activeWorkspace?.id
        val isStarred = channelId in _state.value.starredChannelIds
        _state.update { st ->
            val next = if (isStarred) st.starredChannelIds - channelId else st.starredChannelIds + channelId
            st.copy(starredChannelIds = next)
        }
        viewModelScope.launch {
            runCatching {
                if (isStarred) client.unstarChannel(channelId, wsId) else client.starChannel(channelId, wsId)
            }.onFailure { err ->
                // Revert optimistic update
                _state.update { st ->
                    val reverted = if (isStarred) st.starredChannelIds + channelId else st.starredChannelIds - channelId
                    st.copy(starredChannelIds = reverted, error = err.message)
                }
            }
        }
    }

    // Channel Notification Preferences
    fun setChannelNotificationLevel(channelId: String, level: String) {
        val client = api ?: return
        viewModelScope.launch {
            runCatching {
                val pref = client.setChannelNotificationLevel(channelId, level)
                _state.update { st ->
                    st.copy(
                        notifPrefsByChannel = st.notifPrefsByChannel + (pref.channelId to pref.level),
                        statusMessage = "Notifications: ${pref.level}",
                    )
                }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    // Channel Details (Pins, Members, Files)
    fun loadChannelDetails(channelId: String) {
        val client = api ?: return
        viewModelScope.launch {
            val pinsDef = async { runCatching { client.listChannelPins(channelId) }.getOrDefault(emptyList()) }
            val membersDef = async { runCatching { client.listChannelMembers(channelId) }.getOrDefault(emptyList()) }
            val filesDef = async { runCatching { client.listChannelFiles(channelId) }.getOrDefault(emptyList()) }
            val pins = pinsDef.await()
            val members = membersDef.await()
            val files = filesDef.await()
            _state.update { st ->
                if (st.activeChannelId != channelId) st
                else st.copy(channelPins = pins, channelMembers = members, channelFiles = files)
            }
        }
    }

    fun togglePinMessage(channelId: String, messageId: String) {
        val client = api ?: return
        val isPinned = _state.value.channelPins.any { it.messageId == messageId }
        viewModelScope.launch {
            runCatching {
                if (isPinned) {
                    client.unpinMessage(channelId, messageId)
                    _state.update { st ->
                        st.copy(
                            channelPins = st.channelPins.filterNot { it.messageId == messageId },
                            statusMessage = "Message unpinned",
                        )
                    }
                } else {
                    val pin = client.pinMessage(channelId, messageId)
                    _state.update { st ->
                        val next = listOf(pin) + st.channelPins.filterNot { it.messageId == pin.messageId }
                        st.copy(channelPins = next, statusMessage = "Message pinned")
                    }
                }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    fun addChannelMember(channelId: String, actorId: String) {
        val client = api ?: return
        viewModelScope.launch {
            runCatching {
                client.addChannelMember(channelId, actorId)
                val members = client.listChannelMembers(channelId)
                _state.update { it.copy(channelMembers = members, statusMessage = "Member added") }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    fun removeChannelMember(channelId: String, actorId: String) {
        val client = api ?: return
        viewModelScope.launch {
            runCatching {
                client.removeChannelMember(channelId, actorId)
                val members = client.listChannelMembers(channelId)
                _state.update { it.copy(channelMembers = members, statusMessage = "Member removed") }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    // Bookmarks (Later), Threads, Activity
    fun toggleBookmark(messageId: String) {
        val client = api ?: return
        val wsId = _state.value.activeWorkspace?.id
        val saved = messageId in _state.value.bookmarkedMessageIds
        viewModelScope.launch {
            runCatching {
                if (saved) {
                    client.removeBookmark(messageId, wsId)
                    _state.update { st ->
                        st.copy(
                            bookmarkedMessageIds = st.bookmarkedMessageIds - messageId,
                            bookmarks = st.bookmarks.filterNot { it.messageId == messageId },
                            statusMessage = "Removed from Later",
                        )
                    }
                } else {
                    val item = client.addBookmark(messageId, wsId)
                    _state.update { st ->
                        val next = listOf(item) + st.bookmarks.filterNot { it.messageId == item.messageId }
                        st.copy(
                            bookmarkedMessageIds = st.bookmarkedMessageIds + messageId,
                            bookmarks = next,
                            statusMessage = "Saved for Later",
                        )
                    }
                }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    fun refreshThreads() {
        val client = api ?: return
        val wsId = _state.value.activeWorkspace?.id ?: return
        viewModelScope.launch {
            runCatching {
                val list = client.listThreads(wsId)
                _state.update { it.copy(threads = list) }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    fun refreshActivity() {
        val client = api ?: return
        val wsId = _state.value.activeWorkspace?.id ?: return
        viewModelScope.launch {
            runCatching {
                val list = client.listActivity(wsId)
                _state.update { it.copy(activityItems = list) }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    fun refreshBookmarks() {
        val client = api ?: return
        val wsId = _state.value.activeWorkspace?.id
        viewModelScope.launch {
            runCatching {
                val list = client.listBookmarks(wsId)
                _state.update {
                    it.copy(
                        bookmarks = list,
                        bookmarkedMessageIds = list.map { b -> b.messageId }.toSet(),
                    )
                }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    // Reminders & Scheduled Messages
    fun refreshRemindersAndScheduled() {
        val client = api ?: return
        val wsId = _state.value.activeWorkspace?.id
        viewModelScope.launch {
            val rDef = async { runCatching { client.listReminders(wsId) }.getOrNull() }
            val sDef = async { runCatching { client.listScheduledMessages(wsId) }.getOrNull() }
            val rList = rDef.await()
            val sList = sDef.await()
            _state.update { st ->
                st.copy(
                    reminders = rList ?: st.reminders,
                    scheduledMessages = sList ?: st.scheduledMessages,
                )
            }
        }
    }

    fun createReminder(channelId: String, text: String, remindAt: Long) {
        val client = api ?: return
        val wsId = _state.value.activeWorkspace?.id
        if (text.isBlank()) return
        viewModelScope.launch {
            runCatching {
                val rem = client.createReminder(channelId, text.trim(), remindAt, wsId)
                _state.update { st ->
                    st.copy(
                        reminders = (st.reminders + rem).sortedBy { it.remindAt },
                        statusMessage = "Reminder created",
                    )
                }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    fun deleteReminder(reminderId: String) {
        val client = api ?: return
        val wsId = _state.value.activeWorkspace?.id
        viewModelScope.launch {
            runCatching {
                client.deleteReminder(reminderId, wsId)
                _state.update { st ->
                    st.copy(
                        reminders = st.reminders.filterNot { it.id == reminderId },
                        statusMessage = "Reminder deleted",
                    )
                }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    fun scheduleMessage(channelId: String, body: String, sendAt: Long, threadRootId: String = "") {
        val client = api ?: return
        val clean = body.trim()
        if (clean.isEmpty()) return
        viewModelScope.launch {
            runCatching {
                val scheduled = client.scheduleMessage(channelId, clean, sendAt, threadRootId)
                _state.update { st ->
                    st.copy(
                        scheduledMessages = (st.scheduledMessages + scheduled).sortedBy { it.sendAt },
                        statusMessage = "Message scheduled",
                    )
                }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    fun cancelScheduledMessage(scheduledId: String) {
        val client = api ?: return
        val wsId = _state.value.activeWorkspace?.id
        viewModelScope.launch {
            runCatching {
                client.cancelScheduledMessage(scheduledId, wsId)
                _state.update { st ->
                    st.copy(
                        scheduledMessages = st.scheduledMessages.filterNot { it.id == scheduledId },
                        statusMessage = "Scheduled message canceled",
                    )
                }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    // DMs & Group DMs
    fun openDm(actor: Actor) {
        if (actor.id == _state.value.me?.id) return
        openGroupDm(listOf(actor.id))
    }

    fun openGroupDm(participantActorIds: List<String>) {
        val client = api ?: return
        val ws = _state.value.activeWorkspace ?: return
        val myId = _state.value.me?.id
        val ids = participantActorIds.filter { it.isNotBlank() && it != myId }.distinct()
        if (ids.isEmpty()) return
        viewModelScope.launch {
            runCatching {
                val dm = client.createOrGetDm(ws.id, ids)
                _state.update { st ->
                    val next = if (st.channels.any { it.id == dm.id }) st.channels else st.channels + dm
                    st.copy(channels = next)
                }
                socket?.subscribe(listOf(dm.id))
                selectChannel(dm.id)
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    fun createChannel(name: String, isPrivate: Boolean, topic: String) {
        val client = api ?: return
        val ws = _state.value.activeWorkspace ?: return
        viewModelScope.launch {
            runCatching {
                val ch = client.createChannel(ws.id, name.lowercase().replace(" ", "-"), if (isPrivate) "private" else "public", topic)
                _state.update { st -> st.copy(channels = if (st.channels.any { it.id == ch.id }) st.channels else st.channels + ch) }
                socket?.subscribe(listOf(ch.id))
                selectChannel(ch.id)
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
        }
    }

    fun startOrJoinJam(title: String = "") {
        val client = api ?: return
        val ch = _state.value.activeChannel ?: return
        viewModelScope.launch {
            runCatching {
                val res = client.startOrJoinJam(ch.id, title.ifBlank { "${ch.name} Sync" })
                val trs = runCatching { client.listJamTranscripts(res.jam.id) }.getOrDefault(emptyList())
                _state.update {
                    it.copy(
                        joinedJam = res,
                        activeJamByChannel = it.activeJamByChannel + (ch.id to res.jam),
                        jamTranscripts = trs,
                    )
                }
            }.onFailure { err -> _state.update { it.copy(error = err.message) } }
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

    suspend fun listReplies(rootId: String, channelId: String? = null): List<Message> {
        val client = api ?: return emptyList()
        val cid = channelId ?: _state.value.activeChannelId ?: return emptyList()
        return runCatching { client.listMessages(cid, threadRootId = rootId).messages }.getOrDefault(emptyList())
    }

    suspend fun sendReply(
        rootId: String,
        body: String,
        alsoSendToChannel: Boolean = false,
        internal: Boolean = false,
        channelId: String? = null,
    ): Message? {
        val client = api ?: return null
        val cid = channelId ?: _state.value.activeChannelId ?: return null
        val broadcast = if (internal) false else alsoSendToChannel
        return runCatching {
            val msg = client.postMessage(
                cid,
                body,
                threadRootId = rootId,
                alsoSendToChannel = broadcast,
                internal = internal,
            )
            if (broadcast) {
                appendMessage(msg)
            }
            msg
        }.getOrNull()
    }

    fun registerFcmToken(fcmToken: String) {
        val client = api ?: return
        viewModelScope.launch { runCatching { client.registerPushDevice(fcmToken, blindWake = true) } }
    }

    // Agents: Profiles, Create, Pause, Revoke, Drafts, Suggestions, Per-Channel Autonomy, Automations
    suspend fun loadAgentProfile(actorId: String): Result<AgentProfile> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        val wsId = _state.value.activeWorkspace?.id
        return runCatching { client.getAgentProfile(actorId, wsId) }.onSuccess { profile ->
            _state.update { st ->
                if (st.activeWorkspace?.id != wsId) st
                else st.copy(agentState = AgentStateReducer.applyProfile(st.agentState, profile))
            }
        }
    }

    suspend fun updateAgentProfile(actorId: String, patch: AgentProfilePatch): Result<AgentProfile> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        val wsId = _state.value.activeWorkspace?.id
        return viewModelScope.async {
            runCatching { client.updateAgentProfile(actorId, patch, wsId) }.onSuccess { profile ->
                if (!profile.enabled && _state.value.activeWorkspace?.id == wsId) {
                    cancelStatusTimersForActor(actorId)
                }
                _state.update { st ->
                    if (st.activeWorkspace?.id != wsId) st
                    else st.copy(
                        agentState = AgentStateReducer.applyProfile(st.agentState, profile),
                        statusMessage = "Agent settings saved",
                    )
                }
            }
        }.await()
    }

    suspend fun setAgentPaused(actorId: String, paused: Boolean): Result<AgentProfile> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        val wsId = _state.value.activeWorkspace?.id
        return viewModelScope.async {
            runCatching {
                client.updateAgentProfile(actorId, AgentProfilePatch(enabled = !paused), wsId)
            }.onSuccess { profile ->
                if (!profile.enabled && _state.value.activeWorkspace?.id == wsId) {
                    cancelStatusTimersForActor(actorId)
                }
                _state.update { st ->
                    if (st.activeWorkspace?.id != wsId) st
                    else st.copy(
                        agentState = AgentStateReducer.applyProfile(st.agentState, profile),
                        statusMessage = if (paused) "Agent paused" else "Agent resumed",
                    )
                }
            }
        }.await()
    }

    suspend fun createAgent(
        request: AgentCreateRequest,
        channelIds: List<String>,
    ): Result<AgentCreationOutcome> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        val wsId = _state.value.activeWorkspace?.id ?: return Result.failure(IllegalStateException("No active workspace"))
        return viewModelScope.async {
            runCatching {
                val res = client.createAgent(wsId, request)
                val addedNames = mutableListOf<String>()
                val warnings = mutableListOf<String>()
                val channelsById = _state.value.channels.associateBy { it.id }
                channelIds.distinct().forEach { cid ->
                    val ch = channelsById[cid]
                    runCatching { client.addChannelMember(cid, res.actor.id, "member") }
                        .onSuccess { if (ch != null) addedNames.add("#${ch.name}") }
                        .onFailure { err ->
                            warnings.add("#${ch?.name ?: cid}: ${err.message ?: "failed to add"}")
                        }
                }
                _state.update { st ->
                    if (st.activeWorkspace?.id != wsId) st
                    else {
                        val nextActors = if (st.actors.any { it.id == res.actor.id }) st.actors else st.actors + res.actor
                        val nextAgents = res.profile?.let { AgentStateReducer.applyProfile(st.agentState, it) } ?: st.agentState
                        st.copy(
                            actors = nextActors,
                            agentState = nextAgents,
                            statusMessage = "Created @${res.actor.handle}",
                        )
                    }
                }
                AgentCreationOutcome(res, addedNames, warnings)
            }
        }.await()
    }

    suspend fun revokeAgent(actorId: String): Result<Unit> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        val wsId = _state.value.activeWorkspace?.id ?: return Result.failure(IllegalStateException("No active workspace"))
        return viewModelScope.async {
            runCatching {
                val res = client.revokeActor(wsId, actorId)
                val revokedSet = (res.revokedActorIds + actorId).toSet()
                if (_state.value.activeWorkspace?.id == wsId) {
                    revokedSet.forEach { cancelStatusTimersForActor(it) }
                }
                _state.update { st ->
                    if (st.activeWorkspace?.id != wsId) st
                    else st.copy(
                        actors = st.actors.map { a -> if (a.id in revokedSet) a.copy(status = "revoked") else a },
                        onlineActorIds = st.onlineActorIds - revokedSet,
                        agentState = AgentStateReducer.clearRevokedActors(st.agentState, revokedSet),
                        inspectedAgent = if (st.inspectedAgent?.id in revokedSet) null else st.inspectedAgent,
                        statusMessage = "Agent revoked",
                    )
                }
            }
        }.await()
    }

    suspend fun sendDraft(draftId: String, channelId: String, editedBody: String? = null): Result<DraftSendResponse> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        val wsId = _state.value.activeWorkspace?.id
        return viewModelScope.async {
            runCatching { client.sendDraft(draftId, editedBody) }.onSuccess { res ->
                if (_state.value.activeWorkspace?.id == wsId) {
                    val msg = res.message
                    if (msg != null && (msg.threadRootId.isNullOrEmpty() || msg.alsoSendToChannel)) {
                        appendMessage(msg)
                    }
                    _state.update { st ->
                        if (st.activeWorkspace?.id != wsId) st
                        else if (res.draft.isVisible) {
                            st.copy(agentState = AgentStateReducer.upsertDraft(st.agentState, res.draft))
                        } else {
                            st.copy(agentState = AgentStateReducer.removeDraft(st.agentState, channelId, draftId))
                        }
                    }
                }
            }
        }.await()
    }

    suspend fun discardDraft(draftId: String, channelId: String): Result<Unit> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        val wsId = _state.value.activeWorkspace?.id
        return viewModelScope.async {
            runCatching {
                client.discardDraft(draftId)
                _state.update { st ->
                    if (st.activeWorkspace?.id != wsId) st
                    else st.copy(agentState = AgentStateReducer.removeDraft(st.agentState, channelId, draftId))
                }
            }
        }.await()
    }

    fun removeStaleDraft(channelId: String, draftId: String) {
        _state.update { st -> st.copy(agentState = AgentStateReducer.removeDraft(st.agentState, channelId, draftId)) }
    }

    suspend fun acceptSuggestion(suggestion: AgentSuggestion): Result<SuggestionAcceptResponse> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        val wsId = _state.value.activeWorkspace?.id
        return viewModelScope.async {
            runCatching { client.acceptSuggestion(suggestion.id) }.onSuccess { res ->
                val nowUnix = System.currentTimeMillis() / 1000L
                _state.update { st ->
                    if (st.activeWorkspace?.id != wsId) st
                    else st.copy(agentState = AgentStateReducer.resolveSuggestion(st.agentState, res.suggestion, nowUnix))
                }
            }
        }.await()
    }

    suspend fun dismissSuggestion(suggestion: AgentSuggestion): Result<Unit> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        val wsId = _state.value.activeWorkspace?.id
        return viewModelScope.async {
            runCatching {
                val resolved = client.dismissSuggestion(suggestion.id)
                _state.update { st ->
                    if (st.activeWorkspace?.id != wsId) st
                    else st.copy(agentState = AgentStateReducer.resolveSuggestion(st.agentState, resolved))
                }
            }
        }.await()
    }

    fun removeStaleSuggestion(channelId: String, suggestionId: String) {
        _state.update { st ->
            st.copy(agentState = AgentStateReducer.removeSuggestion(st.agentState, channelId, suggestionId))
        }
    }

    suspend fun listAgentAutonomy(actorId: String): Result<AgentAutonomyListResponse> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        val wsId = _state.value.activeWorkspace?.id
        return runCatching { client.listAgentAutonomy(actorId, wsId) }
    }

    suspend fun setAgentChannelAutonomy(
        actorId: String,
        channelId: String,
        autonomy: String?,
    ): Result<ChannelAutonomyResponse> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        val wsId = _state.value.activeWorkspace?.id
        return viewModelScope.async {
            runCatching {
                if (autonomy == null) {
                    client.clearAgentChannelAutonomy(actorId, channelId, wsId)
                } else {
                    client.setAgentChannelAutonomy(actorId, channelId, autonomy, wsId)
                }
            }
        }.await()
    }

    suspend fun listAutomations(agentActorId: String): Result<List<AgentAutomation>> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        val wsId = _state.value.activeWorkspace?.id ?: return Result.failure(IllegalStateException("No active workspace"))
        return runCatching { client.listAutomations(wsId, agentActorId) }
    }

    suspend fun createAutomation(payload: AgentAutomationCreate): Result<AgentAutomation> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        val wsId = _state.value.activeWorkspace?.id ?: return Result.failure(IllegalStateException("No active workspace"))
        return viewModelScope.async {
            runCatching { client.createAutomation(wsId, payload) }
        }.await()
    }

    suspend fun updateAutomation(automationId: String, patch: AgentAutomationPatch): Result<AgentAutomation> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        return viewModelScope.async {
            runCatching { client.updateAutomation(automationId, patch) }
        }.await()
    }

    suspend fun deleteAutomation(automationId: String): Result<Unit> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        return viewModelScope.async {
            runCatching { client.deleteAutomation(automationId) }
        }.await()
    }

    suspend fun runAutomationNow(automationId: String): Result<AutomationRunResponse> {
        val client = api ?: return Result.failure(IllegalStateException("Not signed in"))
        return viewModelScope.async {
            runCatching { client.runAutomationNow(automationId) }
        }.await()
    }

    fun signOut() {
        cancelAgentBackgroundJobs()
        socket?.close()
        socket = null
        store.clear()
        api = null
        _state.value = AwenUiState(serverUrl = _state.value.serverUrl)
    }

    private fun applyActorUpdate(updated: Actor) {
        _state.update { st ->
            st.copy(
                actors = st.actors.map { if (it.id == updated.id) updated else it },
                me = if (st.me?.id == updated.id) updated else st.me,
            )
        }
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
        when (frame.op) {
            "hello" -> {
                val aid = frame.actorId
                if (!aid.isNullOrBlank()) {
                    _state.update { st -> st.copy(onlineActorIds = st.onlineActorIds + aid) }
                }
                val wsId = frame.workspaceId ?: _state.value.activeWorkspace?.id
                if (!wsId.isNullOrBlank()) {
                    viewModelScope.launch {
                        runCatching { api?.getPresence(wsId) }.getOrNull()?.let { res ->
                            _state.update { st ->
                                val next = res.onlineActorIds.toMutableSet()
                                if (!aid.isNullOrBlank()) next.add(aid)
                                st.copy(
                                    onlineActorIds = next,
                                    agentState = AgentStateReducer.applyPresence(
                                        st.agentState,
                                        res.pausedAgentIds,
                                        res.agentClients,
                                    ),
                                )
                            }
                        }
                    }
                }
                return
            }
            "ephemeral" -> {
                when (frame.type) {
                    "presence.updated" -> {
                        val aid = frame.resolvedPresenceActorId
                        val isOnline = frame.resolvedPresenceOnline
                        if (!aid.isNullOrBlank() && isOnline != null) {
                            _state.update { st ->
                                val next = if (isOnline) st.onlineActorIds + aid else st.onlineActorIds - aid
                                st.copy(onlineActorIds = next)
                            }
                        }
                    }
                    "agent.status" -> {
                        frame.resolvedAgentStatus?.let { applyAgentStatusWithTimer(it) }
                    }
                    "agent.client_updated" -> {
                        val aid = frame.resolvedAgentClientActorId
                        val clientName = frame.resolvedAgentClientName
                        if (!aid.isNullOrBlank() && clientName != null) {
                            _state.update { st ->
                                st.copy(
                                    agentState = AgentStateReducer.applyClientUpdated(st.agentState, aid, clientName),
                                )
                            }
                        }
                    }
                    "typing" -> {
                        val cid = frame.channelId
                        val aid = frame.actorId
                        val rootId = frame.threadRootId?.takeIf { it.isNotBlank() }
                        val label = frame.label?.trim().orEmpty()
                        if (!cid.isNullOrBlank() && !aid.isNullOrBlank() && aid != _state.value.me?.id) {
                            recordTyping(cid, aid, threadRootId = rootId, label = label)
                        }
                    }
                    "jam.transcribing" -> {
                        frame.resolvedJamTranscribing?.let { upd ->
                            _state.update { st ->
                                val existing = st.activeJamByChannel[upd.channelId]
                                val updatedJam = when {
                                    upd.jam != null -> upd.jam.copy(
                                        transcribing = upd.transcribing,
                                        listeningAgentIds = upd.listeningAgentIds,
                                    )
                                    existing != null && existing.id == upd.jamId -> existing.copy(
                                        transcribing = upd.transcribing,
                                        listeningAgentIds = upd.listeningAgentIds,
                                    )
                                    else -> null
                                }
                                val nextActive = if (updatedJam != null) {
                                    st.activeJamByChannel + (upd.channelId to updatedJam)
                                } else {
                                    st.activeJamByChannel
                                }
                                val nextJoined = st.joinedJam?.let { joined ->
                                    if (joined.jam.id == upd.jamId) {
                                        joined.copy(
                                            jam = joined.jam.copy(
                                                transcribing = upd.transcribing,
                                                listeningAgentIds = upd.listeningAgentIds,
                                            ),
                                        )
                                    } else {
                                        joined
                                    }
                                }
                                st.copy(activeJamByChannel = nextActive, joinedJam = nextJoined)
                            }
                        }
                    }
                }
                return
            }
            "event" -> {
                val evt = frame.event ?: return
                handleEvent(evt)
            }
        }
    }

    private fun handleEvent(evt: AwenEvent) {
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
                clearTyping(msg.channelId, msg.authorId, msg.threadRootId)
                _state.update { st ->
                    st.copy(
                        agentState = AgentStateReducer.clearAcceptedSuggestionsForMessage(
                            st.agentState,
                            channelId = msg.channelId,
                            authorId = msg.authorId,
                            threadRootId = msg.threadRootId,
                        ),
                    )
                }
                val isReply = !msg.threadRootId.isNullOrEmpty()
                if (isReply) {
                    _state.update { st ->
                        val cur = st.messagesByChannel[msg.channelId].orEmpty()
                        var updated = cur.map { m ->
                            if (m.id == msg.threadRootId) {
                                val nextParticipants = if (msg.authorId in m.threadParticipantIds) {
                                    m.threadParticipantIds
                                } else {
                                    (m.threadParticipantIds + msg.authorId).takeLast(4)
                                }
                                m.copy(
                                    replyCount = m.replyCount + 1,
                                    lastReplyAt = msg.createdAt,
                                    threadParticipantIds = nextParticipants,
                                )
                            } else {
                                m
                            }
                        }
                        if (msg.alsoSendToChannel && updated.none { it.id == msg.id }) {
                            updated = updated + msg
                        }
                        st.copy(messagesByChannel = st.messagesByChannel + (msg.channelId to updated))
                    }
                    if (msg.alsoSendToChannel) {
                        handleMessageReadOrUnread(msg)
                    }
                } else {
                    appendMessage(msg)
                    handleMessageReadOrUnread(msg)
                }
            }
            "message.updated" -> runCatching { json.decodeFromString<Message>(evt.payloadJson) }.onSuccess { msg ->
                _state.update { st ->
                    val list = st.messagesByChannel[msg.channelId].orEmpty().map { if (it.id == msg.id) msg else it }
                    st.copy(messagesByChannel = st.messagesByChannel + (msg.channelId to list))
                }
            }
            "message.unfurls_updated" -> {
                @Serializable
                data class UnfurlsPayload(
                    @SerialName("message_id") val messageId: String,
                    @SerialName("channel_id") val channelId: String,
                    val unfurls: List<LinkUnfurl> = emptyList(),
                )
                runCatching { json.decodeFromString<UnfurlsPayload>(evt.payloadJson) }.onSuccess { upd ->
                    _state.update { st ->
                        val list = st.messagesByChannel[upd.channelId].orEmpty().map { m ->
                            if (m.id == upd.messageId) m.copy(unfurls = upd.unfurls) else m
                        }
                        val nextPins = st.channelPins.map { p ->
                            if (p.messageId == upd.messageId) p.copy(message = p.message.copy(unfurls = upd.unfurls)) else p
                        }
                        st.copy(
                            messagesByChannel = st.messagesByChannel + (upd.channelId to list),
                            channelPins = nextPins,
                        )
                    }
                }
            }
            "message.deleted" -> {
                @Serializable
                data class Del(
                    @SerialName("message_id") val messageId: String,
                    @SerialName("channel_id") val channelId: String,
                    @SerialName("thread_root_id") val threadRootId: String? = null,
                )
                runCatching { json.decodeFromString<Del>(evt.payloadJson) }.onSuccess { d ->
                    _state.update { st ->
                        val list = st.messagesByChannel[d.channelId].orEmpty()
                            .filterNot { it.id == d.messageId }
                            .map { m ->
                                if (!d.threadRootId.isNullOrEmpty() && m.id == d.threadRootId) {
                                    m.copy(replyCount = (m.replyCount - 1).coerceAtLeast(0))
                                } else {
                                    m
                                }
                            }
                        st.copy(
                            messagesByChannel = st.messagesByChannel + (d.channelId to list),
                            channelPins = st.channelPins.filterNot { it.messageId == d.messageId },
                            bookmarks = st.bookmarks.filterNot { it.messageId == d.messageId },
                            bookmarkedMessageIds = st.bookmarkedMessageIds - d.messageId,
                        )
                    }
                }
            }
            "channel.pin_added" -> runCatching { json.decodeFromString<ChannelPin>(evt.payloadJson) }.onSuccess { pin ->
                _state.update { st ->
                    if (st.activeChannelId != pin.channelId) st
                    else st.copy(channelPins = listOf(pin) + st.channelPins.filterNot { it.messageId == pin.messageId })
                }
            }
            "channel.pin_removed" -> {
                @Serializable
                data class PinRem(
                    @SerialName("channel_id") val channelId: String,
                    @SerialName("message_id") val messageId: String,
                )
                runCatching { json.decodeFromString<PinRem>(evt.payloadJson) }.onSuccess { rem ->
                    _state.update { st ->
                        if (st.activeChannelId != rem.channelId) st
                        else st.copy(channelPins = st.channelPins.filterNot { it.messageId == rem.messageId })
                    }
                }
            }
            "member.joined" -> {
                @Serializable
                data class MemberJoined(@SerialName("channel_id") val channelId: String? = null)
                runCatching { json.decodeFromString<MemberJoined>(evt.payloadJson) }.onSuccess { mj ->
                    val cid = mj.channelId ?: _state.value.activeChannelId
                    if (cid != null && cid == _state.value.activeChannelId) {
                        viewModelScope.launch {
                            runCatching { api?.listChannelMembers(cid) }.getOrNull()?.let { members ->
                                _state.update { it.copy(channelMembers = members) }
                            }
                        }
                    }
                }
            }
            "channel.member_removed" -> {
                @Serializable
                data class MemberRemoved(
                    @SerialName("channel_id") val channelId: String,
                    @SerialName("actor_id") val actorId: String,
                )
                runCatching { json.decodeFromString<MemberRemoved>(evt.payloadJson) }.onSuccess { rem ->
                    if (rem.channelId == _state.value.activeChannelId) {
                        _state.update { st ->
                            st.copy(channelMembers = st.channelMembers.filterNot { it.actor.id == rem.actorId })
                        }
                    }
                    if (rem.actorId == _state.value.me?.id) {
                        _state.update { st ->
                            val remaining = st.channels.filterNot { it.id == rem.channelId }
                            st.copy(
                                channels = remaining,
                                activeChannelId = if (st.activeChannelId == rem.channelId) remaining.firstOrNull()?.id else st.activeChannelId,
                            )
                        }
                    }
                }
            }
            "actor.status_updated" -> {
                @Serializable
                data class StatusUpd(
                    @SerialName("actor_id") val actorId: String,
                    @SerialName("status_text") val statusText: String = "",
                    @SerialName("status_emoji") val statusEmoji: String = "",
                )
                runCatching { json.decodeFromString<StatusUpd>(evt.payloadJson) }.onSuccess { upd ->
                    _state.update { st ->
                        st.copy(
                            actors = st.actors.map { a ->
                                if (a.id == upd.actorId) a.copy(statusText = upd.statusText, statusEmoji = upd.statusEmoji) else a
                            },
                            me = if (st.me?.id == upd.actorId) {
                                st.me?.copy(statusText = upd.statusText, statusEmoji = upd.statusEmoji)
                            } else {
                                st.me
                            },
                        )
                    }
                }
            }
            "actor.dnd_updated" -> {
                @Serializable
                data class DndUpd(
                    @SerialName("actor_id") val actorId: String,
                    @SerialName("dnd_until") val dndUntil: Long = 0L,
                )
                runCatching { json.decodeFromString<DndUpd>(evt.payloadJson) }.onSuccess { upd ->
                    _state.update { st ->
                        val isMe = st.me?.id == upd.actorId
                        st.copy(
                            actors = st.actors.map { a ->
                                if (a.id == upd.actorId) a.copy(dndUntil = upd.dndUntil) else a
                            },
                            me = if (isMe) st.me?.copy(dndUntil = upd.dndUntil) else st.me,
                            dndUntil = if (isMe) upd.dndUntil else st.dndUntil,
                        )
                    }
                }
            }
            "workspace.emoji_added" -> runCatching { json.decodeFromString<CustomEmoji>(evt.payloadJson) }.onSuccess { ce ->
                _state.update { st ->
                    val next = (st.customEmoji.filterNot { it.shortcode == ce.shortcode } + ce)
                        .sortedBy { it.shortcode }
                    st.copy(customEmoji = next)
                }
            }
            "workspace.emoji_removed" -> {
                @Serializable
                data class EmojiRem(val id: String? = null, val shortcode: String? = null)
                runCatching { json.decodeFromString<EmojiRem>(evt.payloadJson) }.onSuccess { rem ->
                    _state.update { st ->
                        st.copy(
                            customEmoji = st.customEmoji.filterNot {
                                (rem.shortcode != null && it.shortcode == rem.shortcode) ||
                                    (rem.id != null && it.id == rem.id)
                            },
                        )
                    }
                }
            }
            "reminder.triggered" -> runCatching { json.decodeFromString<Reminder>(evt.payloadJson) }.onSuccess { rem ->
                val myId = _state.value.me?.id
                if (myId == null || rem.actorId == myId) {
                    _state.update { st ->
                        st.copy(
                            reminders = st.reminders.filterNot { it.id == rem.id },
                            triggeredReminders = if (st.triggeredReminders.any { it.id == rem.id }) {
                                st.triggeredReminders
                            } else {
                                listOf(rem) + st.triggeredReminders
                            },
                        )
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
            "agent.draft", "agent.draft_updated" -> runCatching { json.decodeFromString<AgentDraft>(evt.payloadJson) }.onSuccess { draft ->
                _state.update { st -> st.copy(agentState = AgentStateReducer.upsertDraft(st.agentState, draft)) }
            }
            "agent.draft_resolved" -> runCatching { json.decodeFromString<AgentDraft>(evt.payloadJson) }.onSuccess { draft ->
                _state.update { st -> st.copy(agentState = AgentStateReducer.removeDraft(st.agentState, draft.channelId, draft.id)) }
            }
            "agent.suggestion" -> runCatching { json.decodeFromString<AgentSuggestion>(evt.payloadJson) }.onSuccess { sug ->
                _state.update { st -> st.copy(agentState = AgentStateReducer.upsertSuggestion(st.agentState, sug)) }
            }
            "agent.suggestion_resolved" -> runCatching { json.decodeFromString<AgentSuggestion>(evt.payloadJson) }.onSuccess { sug ->
                _state.update { st -> st.copy(agentState = AgentStateReducer.resolveSuggestion(st.agentState, sug)) }
            }
            "agent.profile_updated" -> runCatching { json.decodeFromString<AgentProfile>(evt.payloadJson) }.onSuccess { profile ->
                if (!profile.enabled) cancelStatusTimersForActor(profile.actorId)
                _state.update { st -> st.copy(agentState = AgentStateReducer.applyProfile(st.agentState, profile)) }
            }
            "jam.started" -> runCatching { json.decodeFromString<Jam>(evt.payloadJson) }.onSuccess { jam ->
                _state.update { st ->
                    val nextJoined = st.joinedJam?.let { j -> if (j.jam.id == jam.id) j.copy(jam = jam) else j }
                    st.copy(
                        activeJamByChannel = st.activeJamByChannel + (jam.channelId to jam),
                        joinedJam = nextJoined,
                    )
                }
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

    private fun handleMessageReadOrUnread(msg: Message) {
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

    private fun appendMessage(msg: Message) {
        _state.update { st ->
            val cur = st.messagesByChannel[msg.channelId].orEmpty()
            if (cur.any { it.id == msg.id }) st
            else st.copy(messagesByChannel = st.messagesByChannel + (msg.channelId to cur + msg))
        }
    }

    private fun prefetchAgentProfiles(actors: List<Actor>, wsId: String) {
        val client = api ?: return
        agentProfilePrefetchJob?.cancel()
        val agents = actors.filter { it.isAgent && !it.isRevoked }
        if (agents.isEmpty()) return
        agentProfilePrefetchJob = viewModelScope.launch {
            agents.forEach { ag ->
                val profile = runCatching { client.getAgentProfile(ag.id, wsId) }.getOrNull() ?: return@forEach
                _state.update { st ->
                    if (st.activeWorkspace?.id != wsId) st
                    else st.copy(agentState = AgentStateReducer.applyProfile(st.agentState, profile))
                }
            }
        }
    }

    private fun applyAgentStatusWithTimer(status: AgentStatus) {
        val key = status.statusKey
        agentStatusExpiryJobs.remove(key)?.cancel()
        val nowUnix = System.currentTimeMillis() / 1000L
        _state.update { st ->
            st.copy(agentState = AgentStateReducer.applyAgentStatus(st.agentState, status, nowUnix))
        }
        if (status.isIdle || status.isExpired(nowUnix)) return
        val delayMs = computeStatusExpiryDelayMs(status, nowUnix)
        val updatedAt = status.updatedAt
        agentStatusExpiryJobs[key] = viewModelScope.launch {
            delay(delayMs)
            _state.update { st ->
                val current = st.agentState.statusesByKey[key]
                if (current != null && current.updatedAt == updatedAt) {
                    st.copy(agentState = st.agentState.copy(statusesByKey = st.agentState.statusesByKey - key))
                } else {
                    st
                }
            }
            agentStatusExpiryJobs.remove(key)
        }
    }

    private fun scheduleStatusTimersForChannel(channelId: String, statuses: List<AgentStatus>) {
        val prefixKeys = agentStatusExpiryJobs.keys.filter { it.contains(":$channelId:") }
        prefixKeys.forEach { k -> agentStatusExpiryJobs.remove(k)?.cancel() }
        val nowUnix = System.currentTimeMillis() / 1000L
        statuses.forEach { status ->
            if (!status.isIdle && !status.isExpired(nowUnix)) {
                val key = status.statusKey
                val delayMs = computeStatusExpiryDelayMs(status, nowUnix)
                val updatedAt = status.updatedAt
                agentStatusExpiryJobs[key] = viewModelScope.launch {
                    delay(delayMs)
                    _state.update { st ->
                        val current = st.agentState.statusesByKey[key]
                        if (current != null && current.updatedAt == updatedAt) {
                            st.copy(agentState = st.agentState.copy(statusesByKey = st.agentState.statusesByKey - key))
                        } else {
                            st
                        }
                    }
                    agentStatusExpiryJobs.remove(key)
                }
            }
        }
    }

    private fun computeStatusExpiryDelayMs(status: AgentStatus, nowUnix: Long): Long {
        val exp = status.expiresAt
        val secs = if (exp != null && exp > nowUnix) (exp - nowUnix).coerceAtMost(90L) else 60L
        return (secs * 1_000L).coerceAtLeast(1_000L)
    }

    private fun cancelStatusTimersForActor(actorId: String) {
        val keys = agentStatusExpiryJobs.keys.filter { it.startsWith("$actorId:") }
        keys.forEach { k -> agentStatusExpiryJobs.remove(k)?.cancel() }
    }

    private fun recordTyping(
        channelId: String,
        actorId: String,
        threadRootId: String? = null,
        label: String = "",
    ) {
        val cleanRoot = threadRootId?.takeIf { it.isNotBlank() }
        val key = "$channelId:${cleanRoot.orEmpty()}:$actorId"
        typingExpiryJobs.remove(key)?.cancel()
        _state.update { st ->
            if (cleanRoot != null) {
                val nextMap = st.typingByThread[cleanRoot].orEmpty() + (actorId to label)
                st.copy(typingByThread = st.typingByThread + (cleanRoot to nextMap))
            } else {
                val nextMap = st.typingByChannel[channelId].orEmpty() + (actorId to label)
                st.copy(typingByChannel = st.typingByChannel + (channelId to nextMap))
            }
        }
        typingExpiryJobs[key] = viewModelScope.launch {
            delay(3_500L)
            clearTyping(channelId, actorId, cleanRoot)
        }
    }

    private fun clearTyping(channelId: String, actorId: String, threadRootId: String? = null) {
        val cleanRoot = threadRootId?.takeIf { it.isNotBlank() }
        val key = "$channelId:${cleanRoot.orEmpty()}:$actorId"
        typingExpiryJobs.remove(key)?.cancel()
        _state.update { st ->
            if (cleanRoot != null) {
                val cur = st.typingByThread[cleanRoot] ?: return@update st
                val next = cur - actorId
                st.copy(
                    typingByThread = if (next.isEmpty()) st.typingByThread - cleanRoot
                    else st.typingByThread + (cleanRoot to next),
                )
            } else {
                val cur = st.typingByChannel[channelId] ?: return@update st
                val next = cur - actorId
                st.copy(
                    typingByChannel = if (next.isEmpty()) st.typingByChannel - channelId
                    else st.typingByChannel + (channelId to next),
                )
            }
        }
    }

    private fun cancelAgentBackgroundJobs() {
        agentProfilePrefetchJob?.cancel()
        agentProfilePrefetchJob = null
        agentStatusExpiryJobs.values.forEach { it.cancel() }
        agentStatusExpiryJobs.clear()
        typingExpiryJobs.values.forEach { it.cancel() }
        typingExpiryJobs.clear()
        lastTypingSentByScopeMs.clear()
    }

    override fun onCleared() {
        cancelAgentBackgroundJobs()
        socket?.close()
        super.onCleared()
    }
}
