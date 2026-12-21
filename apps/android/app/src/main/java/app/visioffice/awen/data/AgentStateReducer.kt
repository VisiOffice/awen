package app.visioffice.awen.data

/**
 * Pure immutable state container and reducers for agent profiles, drafts, suggestions,
 * live statuses, paused state, and connected external clients.
 * Kept Android-free so every transition is directly JVM unit-testable.
 */
data class AgentWorkspaceState(
    val profilesById: Map<String, AgentProfile> = emptyMap(),
    val pausedAgentIds: Set<String> = emptySet(),
    val agentClientsById: Map<String, String> = emptyMap(),
    val statusesByKey: Map<String, AgentStatus> = emptyMap(),
    val draftsByChannel: Map<String, List<AgentDraft>> = emptyMap(),
    val suggestionsByChannel: Map<String, List<AgentSuggestion>> = emptyMap(),
    val acceptedSuggestions: List<AcceptedSuggestionNotice> = emptyList(),
    val seenAcceptedSuggestionIds: Set<String> = emptySet(),
) {
    fun isAgentPaused(actorId: String): Boolean =
        actorId in pausedAgentIds || profilesById[actorId]?.enabled == false

    fun isAgentWorking(actorId: String, nowUnix: Long = System.currentTimeMillis() / 1000L): Boolean =
        statusesByKey.values.any { st ->
            st.actorId == actorId && !st.isIdle && !st.isExpired(nowUnix)
        }

    fun clientNameFor(actorId: String): String? =
        agentClientsById[actorId]?.takeIf { it.isNotBlank() }
            ?: profilesById[actorId]?.normalizedClientName

    fun activeStatusesFor(
        channelId: String,
        threadRootId: String? = null,
        nowUnix: Long = System.currentTimeMillis() / 1000L,
    ): List<AgentStatus> {
        val normRoot = threadRootId?.takeIf { it.isNotBlank() }
        return statusesByKey.values
            .filter { st ->
                st.channelId == channelId &&
                    st.normalizedThreadRootId == normRoot &&
                    !st.isIdle &&
                    !st.isExpired(nowUnix)
            }
            .sortedBy { it.updatedAt }
    }

    fun pendingDraftsForChannel(channelId: String): List<AgentDraft> =
        draftsByChannel[channelId].orEmpty().filter { it.isVisible }

    fun pendingDraftsForThread(channelId: String, threadRootId: String): List<AgentDraft> =
        draftsByChannel[channelId].orEmpty().filter {
            it.isVisible && it.normalizedThreadRootId == threadRootId
        }

    fun pendingSuggestionsForChannel(channelId: String): List<AgentSuggestion> =
        suggestionsByChannel[channelId].orEmpty().filter { it.isPending }

    fun pendingSuggestionsForThread(channelId: String, threadRootId: String): List<AgentSuggestion> =
        suggestionsByChannel[channelId].orEmpty().filter {
            it.isPending && it.normalizedThreadRootId == threadRootId
        }

    fun acceptedSuggestionsFor(channelId: String, threadRootId: String? = null): List<AcceptedSuggestionNotice> {
        val normRoot = threadRootId?.takeIf { it.isNotBlank() }
        return acceptedSuggestions.filter {
            it.channelId == channelId && it.threadRootId == normRoot
        }
    }
}

object AgentStateReducer {
    private const val MAX_SEEN_ACCEPTED_SUGGESTIONS = 500

    fun canManageAgent(agent: Actor, me: Actor?, workspace: Workspace?): Boolean {
        if (!agent.isAgent || agent.isRevoked || me == null || me.isAgent || me.isRevoked) return false
        if (agent.ownerActorId == me.id) return true
        val role = workspace?.role?.lowercase()
        return role == "owner" || role == "admin"
    }

    fun canResolveDrafts(me: Actor?): Boolean = me != null && !me.isAgent

    fun applyPresence(
        state: AgentWorkspaceState,
        pausedAgentIds: Collection<String>,
        agentClients: Map<String, String>,
    ): AgentWorkspaceState {
        val nextPaused = pausedAgentIds.toSet()
        val updatedProfiles = state.profilesById.mapValues { (actorId, profile) ->
            val shouldBeEnabled = actorId !in nextPaused
            val reportedClient = agentClients[actorId]?.trim()?.takeIf { it.isNotEmpty() }
            if (profile.enabled != shouldBeEnabled || profile.clientName != reportedClient) {
                profile.copy(enabled = shouldBeEnabled, clientName = reportedClient)
            } else {
                profile
            }
        }
        val filteredStatuses = if (nextPaused.isEmpty()) {
            state.statusesByKey
        } else {
            state.statusesByKey.filterValues { it.actorId !in nextPaused }
        }
        return state.copy(
            profilesById = updatedProfiles,
            pausedAgentIds = nextPaused,
            agentClientsById = agentClients.filterValues { it.isNotBlank() },
            statusesByKey = filteredStatuses,
        )
    }

    fun applyProfile(state: AgentWorkspaceState, profile: AgentProfile): AgentWorkspaceState {
        val nextPaused = if (profile.enabled) {
            state.pausedAgentIds - profile.actorId
        } else {
            state.pausedAgentIds + profile.actorId
        }
        val nextClients = state.agentClientsById.toMutableMap()
        val cn = profile.normalizedClientName
        if (cn != null) {
            nextClients[profile.actorId] = cn
        } else if (profile.actorId in nextClients && profile.clientName != null) {
            nextClients.remove(profile.actorId)
        }
        val nextStatuses = if (profile.enabled) {
            state.statusesByKey
        } else {
            state.statusesByKey.filterValues { it.actorId != profile.actorId }
        }
        return state.copy(
            profilesById = state.profilesById + (profile.actorId to profile),
            pausedAgentIds = nextPaused,
            agentClientsById = nextClients,
            statusesByKey = nextStatuses,
        )
    }

    fun applyClientUpdated(
        state: AgentWorkspaceState,
        actorId: String,
        clientName: String,
    ): AgentWorkspaceState {
        val clean = clientName.trim()
        val nextClients = if (clean.isEmpty()) {
            state.agentClientsById - actorId
        } else {
            state.agentClientsById + (actorId to clean)
        }
        val existingProfile = state.profilesById[actorId]
        val nextProfiles = if (existingProfile != null) {
            state.profilesById + (actorId to existingProfile.copy(clientName = clean.ifEmpty { null }))
        } else {
            state.profilesById
        }
        return state.copy(
            agentClientsById = nextClients,
            profilesById = nextProfiles,
        )
    }

    fun applyAgentStatus(
        state: AgentWorkspaceState,
        status: AgentStatus,
        nowUnix: Long = System.currentTimeMillis() / 1000L,
    ): AgentWorkspaceState {
        val key = status.statusKey
        return if (status.isIdle || status.isExpired(nowUnix)) {
            state.copy(statusesByKey = state.statusesByKey - key)
        } else {
            state.copy(statusesByKey = state.statusesByKey + (key to status))
        }
    }

    fun replaceChannelStatuses(
        state: AgentWorkspaceState,
        channelId: String,
        statuses: List<AgentStatus>,
        nowUnix: Long = System.currentTimeMillis() / 1000L,
    ): AgentWorkspaceState {
        val retained = state.statusesByKey.filterValues { it.channelId != channelId }.toMutableMap()
        statuses.forEach { st ->
            if (!st.isIdle && !st.isExpired(nowUnix)) {
                retained[st.statusKey] = st
            }
        }
        return state.copy(statusesByKey = retained)
    }

    fun pruneExpiredStatuses(
        state: AgentWorkspaceState,
        nowUnix: Long = System.currentTimeMillis() / 1000L,
    ): AgentWorkspaceState {
        val next = state.statusesByKey.filterValues { !it.isIdle && !it.isExpired(nowUnix) }
        return if (next.size == state.statusesByKey.size) state else state.copy(statusesByKey = next)
    }

    fun clearStatusesForActor(state: AgentWorkspaceState, actorId: String): AgentWorkspaceState {
        val next = state.statusesByKey.filterValues { it.actorId != actorId }
        return if (next.size == state.statusesByKey.size) state else state.copy(statusesByKey = next)
    }

    fun clearRevokedActors(state: AgentWorkspaceState, actorIds: Collection<String>): AgentWorkspaceState {
        val revoked = actorIds.toSet()
        if (revoked.isEmpty()) return state
        return state.copy(
            statusesByKey = state.statusesByKey.filterValues { it.actorId !in revoked },
            pausedAgentIds = state.pausedAgentIds - revoked,
            agentClientsById = state.agentClientsById.filterKeys { it !in revoked },
            acceptedSuggestions = state.acceptedSuggestions.filterNot { it.agentActorId in revoked },
        )
    }

    fun replaceChannelDrafts(
        state: AgentWorkspaceState,
        channelId: String,
        drafts: List<AgentDraft>,
    ): AgentWorkspaceState {
        val visible = drafts.filter { it.isVisible }.sortedBy { it.createdAt }
        return state.copy(draftsByChannel = state.draftsByChannel + (channelId to visible))
    }

    fun upsertDraft(state: AgentWorkspaceState, draft: AgentDraft): AgentWorkspaceState {
        if (!draft.isVisible) {
            return removeDraft(state, draft.channelId, draft.id)
        }
        val cur = state.draftsByChannel[draft.channelId].orEmpty()
        val next = (cur.filterNot { it.id == draft.id } + draft).sortedBy { it.createdAt }
        val clearedNotices = if (draft.isPending) {
            clearAcceptedSuggestionsMatching(
                state.acceptedSuggestions,
                channelId = draft.channelId,
                agentActorId = draft.agentActorId,
                threadRootId = draft.normalizedThreadRootId,
            )
        } else {
            state.acceptedSuggestions
        }
        return state.copy(
            draftsByChannel = state.draftsByChannel + (draft.channelId to next),
            acceptedSuggestions = clearedNotices,
        )
    }

    fun removeDraft(state: AgentWorkspaceState, channelId: String, draftId: String): AgentWorkspaceState {
        val cur = state.draftsByChannel[channelId] ?: return state
        val next = cur.filterNot { it.id == draftId }
        return if (next.size == cur.size) state else state.copy(draftsByChannel = state.draftsByChannel + (channelId to next))
    }

    fun replaceChannelSuggestions(
        state: AgentWorkspaceState,
        channelId: String,
        suggestions: List<AgentSuggestion>,
    ): AgentWorkspaceState {
        val pending = suggestions.filter { it.isPending }.sortedBy { it.createdAt }
        return state.copy(suggestionsByChannel = state.suggestionsByChannel + (channelId to pending))
    }

    fun upsertSuggestion(state: AgentWorkspaceState, suggestion: AgentSuggestion): AgentWorkspaceState {
        if (!suggestion.isPending) {
            return resolveSuggestion(state, suggestion)
        }
        val cur = state.suggestionsByChannel[suggestion.channelId].orEmpty()
        val next = (cur.filterNot { it.id == suggestion.id } + suggestion).sortedBy { it.createdAt }
        return state.copy(suggestionsByChannel = state.suggestionsByChannel + (suggestion.channelId to next))
    }

    fun resolveSuggestion(
        state: AgentWorkspaceState,
        suggestion: AgentSuggestion,
        nowUnix: Long = System.currentTimeMillis() / 1000L,
    ): AgentWorkspaceState {
        val cur = state.suggestionsByChannel[suggestion.channelId].orEmpty()
        val nextList = cur.filterNot { it.id == suggestion.id }
        val nextMap = if (suggestion.channelId in state.suggestionsByChannel) {
            state.suggestionsByChannel + (suggestion.channelId to nextList)
        } else {
            state.suggestionsByChannel
        }
        val isAccepted = suggestion.state == "accepted"
        val nextSeen = if (isAccepted) {
            recordSeenAcceptedSuggestion(state.seenAcceptedSuggestionIds, suggestion.id)
        } else {
            state.seenAcceptedSuggestionIds
        }
        val nextAccepted = if (isAccepted) {
            if (suggestion.id in state.seenAcceptedSuggestionIds) {
                state.acceptedSuggestions
            } else {
                val notice = AcceptedSuggestionNotice(
                    suggestionId = suggestion.id,
                    channelId = suggestion.channelId,
                    threadRootId = suggestion.normalizedThreadRootId,
                    agentActorId = suggestion.agentActorId,
                    summary = suggestion.summary,
                    acceptedAt = nowUnix,
                )
                state.acceptedSuggestions.filterNot { it.suggestionId == suggestion.id } + notice
            }
        } else {
            state.acceptedSuggestions.filterNot { it.suggestionId == suggestion.id }
        }
        return state.copy(
            suggestionsByChannel = nextMap,
            acceptedSuggestions = nextAccepted,
            seenAcceptedSuggestionIds = nextSeen,
        )
    }

    fun removeSuggestion(state: AgentWorkspaceState, channelId: String, suggestionId: String): AgentWorkspaceState {
        val cur = state.suggestionsByChannel[channelId] ?: return state
        val next = cur.filterNot { it.id == suggestionId }
        return if (next.size == cur.size) state else state.copy(suggestionsByChannel = state.suggestionsByChannel + (channelId to next))
    }

    fun clearAcceptedSuggestionsForMessage(
        state: AgentWorkspaceState,
        channelId: String,
        authorId: String,
        threadRootId: String?,
    ): AgentWorkspaceState {
        val next = clearAcceptedSuggestionsMatching(
            state.acceptedSuggestions,
            channelId = channelId,
            agentActorId = authorId,
            threadRootId = threadRootId?.takeIf { it.isNotBlank() },
        )
        return if (next.size == state.acceptedSuggestions.size) state else state.copy(acceptedSuggestions = next)
    }

    private fun clearAcceptedSuggestionsMatching(
        notices: List<AcceptedSuggestionNotice>,
        channelId: String,
        agentActorId: String,
        threadRootId: String?,
    ): List<AcceptedSuggestionNotice> {
        val normRoot = threadRootId?.takeIf { it.isNotBlank() }
        return notices.filterNot { n ->
            n.channelId == channelId &&
                n.agentActorId == agentActorId &&
                n.threadRootId?.takeIf { it.isNotBlank() } == normRoot
        }
    }

    private fun recordSeenAcceptedSuggestion(seen: Set<String>, suggestionId: String): Set<String> {
        if (suggestionId in seen) return seen
        val next = LinkedHashSet<String>(seen.size + 1)
        next.addAll(seen)
        next.add(suggestionId)
        while (next.size > MAX_SEEN_ACCEPTED_SUGGESTIONS) {
            val it = next.iterator()
            if (it.hasNext()) {
                it.next()
                it.remove()
            } else {
                break
            }
        }
        return next
    }
}
