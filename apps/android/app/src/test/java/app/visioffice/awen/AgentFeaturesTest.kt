package app.visioffice.awen

import app.visioffice.awen.data.*
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AgentFeaturesTest {
    private val json = Json {
        ignoreUnknownKeys = true
        coerceInputValues = true
    }

    private fun actor(
        id: String,
        kind: String = "human",
        handle: String = id,
        displayName: String = id,
        ownerActorId: String? = null,
        status: String = "active",
    ) = Actor(
        id = id,
        workspaceId = "ws_1",
        kind = kind,
        handle = handle,
        displayName = displayName,
        ownerActorId = ownerActorId,
        status = status,
    )

    // MARK: - Model Decoding (full & missing optional fields)

    @Test
    fun decodeAgentProfileFullAndMinimal() {
        val fullRaw = """
            {
              "actor_id": "agt_1",
              "workspace_id": "ws_1",
              "role": "Release assistant",
              "instructions": "Help triage releases.\nKeep replies concise.",
              "model": "anthropic/claude-opus-5-5",
              "autonomy": "suggest",
              "send_mode": "direct",
              "runtime": "external",
              "enabled": false,
              "daily_turn_budget": 50,
              "allowed_tools": ["read_messages", "search"],
              "client_name": "Claude Code",
              "accounts_agent_id": "acct_agt_9",
              "created_at": 1700000001,
              "updated_at": 1700000002
            }
        """.trimIndent()
        val full = json.decodeFromString<AgentProfile>(fullRaw)
        assertEquals("agt_1", full.actorId)
        assertEquals("Release assistant", full.role)
        assertEquals("anthropic/claude-opus-5-5", full.normalizedModel)
        assertEquals("suggest", full.autonomy)
        assertEquals("direct", full.sendMode)
        assertEquals("external", full.runtime)
        assertFalse(full.enabled)
        assertEquals(50, full.dailyTurnBudget)
        assertEquals(listOf("read_messages", "search"), full.effectiveAllowedTools)
        assertFalse(full.isUsingDefaultAllowedTools)
        assertEquals("Claude Code", full.normalizedClientName)
        assertEquals("acct_agt_9", full.accountsAgentId)

        // Minimal payload (older server omitting optional fields)
        val minimalRaw = """{"actor_id":"agt_2"}"""
        val minimal = json.decodeFromString<AgentProfile>(minimalRaw)
        assertEquals("agt_2", minimal.actorId)
        assertEquals("", minimal.instructions)
        assertEquals("on_request", minimal.autonomy)
        assertEquals("draft", minimal.sendMode)
        assertEquals("hosted", minimal.runtime)
        assertTrue(minimal.enabled)
        assertNull(minimal.dailyTurnBudget)
        assertNull(minimal.allowedTools)
        assertEquals(AgentDefaults.DEFAULT_ALLOWED_TOOLS, minimal.effectiveAllowedTools)
        assertTrue(minimal.isUsingDefaultAllowedTools)
    }

    @Test
    fun decodeDraftSuggestionAutonomyAutomationAndMessageFields() {
        val draftSend = json.decodeFromString<DraftSendResponse>(
            """
            {
              "draft": {
                "id": "drf_1",
                "workspace_id": "ws_1",
                "channel_id": "ch_1",
                "thread_root_id": "msg_root",
                "agent_actor_id": "agt_1",
                "body": "Shipped v1.2",
                "state": "edited_sent",
                "resolved_by": "act_human",
                "resolved_at": 1700000100,
                "message_id": "msg_55",
                "created_at": 1700000050
              },
              "message": {
                "id": "msg_55",
                "seq": 99,
                "workspace_id": "ws_1",
                "channel_id": "ch_1",
                "thread_root_id": "msg_root",
                "author_id": "agt_1",
                "body": "Shipped v1.2!",
                "approval": {
                  "approved_by": "act_human",
                  "edited": true,
                  "draft_id": "drf_1"
                },
                "proactive": true,
                "created_at": 1700000100
              }
            }
            """.trimIndent(),
        )
        assertFalse(draftSend.draft.isPending)
        assertEquals("msg_root", draftSend.draft.normalizedThreadRootId)
        val sentMsg = requireNotNull(draftSend.message)
        assertEquals("act_human", sentMsg.approval?.approvedBy)
        assertEquals(true, sentMsg.approval?.edited)
        assertEquals("drf_1", sentMsg.approval?.draftId)
        assertTrue(sentMsg.proactive)

        // External draft send response omits message and keeps draft visible in sending state
        val extDraftSend = json.decodeFromString<DraftSendResponse>(
            """
            {
              "draft": {
                "id": "drf_ext_1",
                "workspace_id": "ws_1",
                "channel_id": "ch_1",
                "agent_actor_id": "agt_1",
                "body": "External email reply",
                "state": "sending",
                "delivery_mode": "external",
                "external_ref": "email_99",
                "edited": true,
                "resolved_by": "act_human",
                "resolved_at": 1700000100,
                "created_at": 1700000050
              }
            }
            """.trimIndent(),
        )
        assertNull(extDraftSend.message)
        assertTrue(extDraftSend.draft.isSending)
        assertTrue(extDraftSend.draft.isVisible)
        assertEquals("external", extDraftSend.draft.deliveryMode)
        assertEquals("email_99", extDraftSend.draft.externalRef)
        assertTrue(extDraftSend.draft.edited)

        // Older server message omitting approval and proactive
        val legacyMsg = json.decodeFromString<Message>(
            """{"id":"msg_1","workspace_id":"ws_1","channel_id":"ch_1","author_id":"act_1","body":"hi"}""",
        )
        assertNull(legacyMsg.approval)
        assertFalse(legacyMsg.proactive)

        val sugResp = json.decodeFromString<SuggestionsResponse>(
            """
            {
              "suggestions": [
                {
                  "id": "sug_1",
                  "channel_id": "ch_1",
                  "agent_actor_id": "agt_1",
                  "summary": "Summarize the deploy checklist",
                  "proposed_action": "Post a 3-bullet summary in #eng",
                  "created_at": 1700000200
                }
              ]
            }
            """.trimIndent(),
        )
        assertEquals(1, sugResp.suggestions.size)
        assertTrue(sugResp.suggestions.first().isPending)
        assertNull(sugResp.suggestions.first().normalizedThreadRootId)

        val autoList = json.decodeFromString<AgentAutonomyListResponse>(
            """
            {
              "agent_actor_id": "agt_1",
              "profile_autonomy": "on_request",
              "overrides": [
                {"agent_actor_id": "agt_1", "channel_id": "ch_1", "autonomy": "suggest"}
              ]
            }
            """.trimIndent(),
        )
        assertEquals("suggest", autoList.overrides.first().autonomy)

        val automations = json.decodeFromString<AutomationsResponse>(
            """
            {
              "automations": [
                {
                  "id": "auto_1",
                  "agent_actor_id": "agt_1",
                  "schedule": "0 9 * * 1-5",
                  "channel_id": "ch_1",
                  "prompt": "Post standup digest"
                }
              ]
            }
            """.trimIndent(),
        )
        assertEquals("UTC", automations.automations.first().timezone)
        assertTrue(automations.automations.first().enabled)
    }

    @Test
    fun decodePresenceAndJamOptionalAgentFields() {
        val pres = json.decodeFromString<PresenceResponse>(
            """
            {
              "online_actor_ids": ["act_1"],
              "paused_agent_ids": ["agt_2"],
              "agent_clients": {"agt_1": "Claude Code"}
            }
            """.trimIndent(),
        )
        assertEquals(listOf("agt_2"), pres.pausedAgentIds)
        assertEquals("Claude Code", pres.agentClients["agt_1"])

        val legacyPres = json.decodeFromString<PresenceResponse>("""{"online_actor_ids":["act_1"]}""")
        assertTrue(legacyPres.pausedAgentIds.isEmpty())
        assertTrue(legacyPres.agentClients.isEmpty())

        val jam = json.decodeFromString<Jam>(
            """
            {
              "id": "jam_1",
              "workspace_id": "ws_1",
              "channel_id": "ch_1",
              "title": "Standup",
              "livekit_room": "room_1",
              "started_by": "act_1",
              "transcribing": true,
              "listening_agent_ids": ["agt_1", "agt_2"]
            }
            """.trimIndent(),
        )
        assertTrue(jam.transcribing)
        assertEquals(listOf("agt_1", "agt_2"), jam.listeningAgentIds)

        val legacyJam = json.decodeFromString<Jam>(
            """{"id":"jam_2","workspace_id":"ws_1","channel_id":"ch_1","title":"Old","livekit_room":"r","started_by":"act_1"}""",
        )
        assertFalse(legacyJam.transcribing)
        assertTrue(legacyJam.listeningAgentIds.isEmpty())
    }

    @Test
    fun serializeAgentProfilePatchDistinguishesSetClearAndUnchanged() {
        val patch = AgentProfilePatch(
            instructions = "Be helpful",
            model = PatchField.Clear,
            autonomy = "act",
            dailyTurnBudget = PatchField.Set(25),
            allowedTools = PatchField.Set(listOf("read_messages", "search")),
        )
        val obj = json.parseToJsonElement(patch.toJsonString(json)).jsonObject
        assertEquals("Be helpful", obj["instructions"]?.jsonPrimitive?.content)
        assertEquals(JsonNull, obj["model"])
        assertEquals("act", obj["autonomy"]?.jsonPrimitive?.content)
        assertEquals("25", obj["daily_turn_budget"]?.jsonPrimitive?.content)
        assertEquals(2, obj["allowed_tools"]?.jsonArray?.size)
        assertFalse("send_mode" in obj)
        assertFalse("enabled" in obj)
    }

    // MARK: - WebSocket Ephemeral Frame Parsing

    @Test
    fun parseAgentStatusClientAndJamTranscribingFrames() {
        val statusFrame = AwenSocket.parseFrame(
            """
            {
              "op": "ephemeral",
              "type": "agent.status",
              "channel_id": "ch_1",
              "thread_root_id": "msg_9",
              "actor_id": "agt_1",
              "state": "searching",
              "detail": "checking #eng",
              "payload": {
                "actor_id": "agt_1",
                "channel_id": "ch_1",
                "thread_root_id": "msg_9",
                "state": "searching",
                "detail": "checking #eng",
                "updated_at": 1700001000,
                "expires_at": 1700001060
              },
              "ts": 1700001000
            }
            """.trimIndent(),
        )
        val st = statusFrame?.resolvedAgentStatus
        assertNotNull(st)
        assertEquals("agt_1", st?.actorId)
        assertEquals("ch_1", st?.channelId)
        assertEquals("msg_9", st?.normalizedThreadRootId)
        assertEquals("searching", st?.state)
        assertEquals("checking #eng", st?.detail)
        assertEquals(1700001060L, st?.expiresAt)

        // Fallback when only top-level fields are sent
        val flatStatus = AwenSocket.parseFrame(
            """{"op":"ephemeral","type":"agent.status","channel_id":"ch_1","actor_id":"agt_2","state":"thinking","ts":1700001005}""",
        )?.resolvedAgentStatus
        assertNotNull(flatStatus)
        assertEquals("thinking", flatStatus?.state)
        assertNull(flatStatus?.normalizedThreadRootId)

        val clientFrame = AwenSocket.parseFrame(
            """{"op":"ephemeral","type":"agent.client_updated","actor_id":"agt_1","client_name":"Claude Code","payload":{"actor_id":"agt_1","client_name":"Claude Code"},"ts":1700001010}""",
        )
        assertEquals("agt_1", clientFrame?.resolvedAgentClientActorId)
        assertEquals("Claude Code", clientFrame?.resolvedAgentClientName)

        val jamFrame = AwenSocket.parseFrame(
            """
            {
              "op": "ephemeral",
              "type": "jam.transcribing",
              "channel_id": "ch_1",
              "jam_id": "jam_1",
              "transcribing": true,
              "listening_agent_ids": ["agt_1"],
              "ts": 1700001020
            }
            """.trimIndent(),
        )
        val jamUpd = jamFrame?.resolvedJamTranscribing
        assertNotNull(jamUpd)
        assertEquals("jam_1", jamUpd?.jamId)
        assertEquals(true, jamUpd?.transcribing)
        assertEquals(listOf("agt_1"), jamUpd?.listeningAgentIds)
    }

    // MARK: - Pure Helpers (Status, Role Summary, Allowed Tools, Mentions)

    @Test
    fun defaultAllowedToolsMatchesServerSafeSet() {
        val expected = listOf(
            "read_messages",
            "read_sync_transcript",
            "search",
            "reply_in_thread",
            "react",
            "set_status",
            "create_draft",
            "create_suggestion",
            "search_pages",
            "read_page",
            "search_glossary",
        )
        assertEquals(expected, AgentDefaults.DEFAULT_ALLOWED_TOOLS)
        assertTrue(AgentDefaults.isUsingDefaultAllowedTools(expected.reversed()))
        assertFalse(AgentDefaults.isUsingDefaultAllowedTools(expected + "post_message"))
        assertFalse(AgentDefaults.isUsingDefaultAllowedTools(expected.drop(1)))
        assertFalse(AgentDefaults.isUsingDefaultAllowedTools(emptyList()))
    }

    @Test
    fun formatStatusRoleSummaryRuntimeAndApprovalText() {
        val stNoDetail = AgentStatus(actorId = "agt_1", channelId = "ch_1", state = "searching", updatedAt = 10L)
        assertEquals("Scout is searching…", formatAgentStatusLine(stNoDetail, "Scout"))

        val stWithDetail = stNoDetail.copy(detail = "reading #release")
        assertEquals("Scout is searching — reading #release", formatAgentStatusLine(stWithDetail, "Scout"))

        val actors = mapOf(
            "u1" to actor("u1", displayName = "Alex"),
            "u2" to actor("u2", displayName = "Maya"),
            "u3" to actor("u3", displayName = "Sam"),
        )
        assertEquals("", formatTypingLine(emptyList(), actors))
        assertEquals("Alex is typing…", formatTypingLine(listOf("u1"), actors))
        assertEquals("Alex and Maya are typing…", formatTypingLine(listOf("u1", "u2"), actors))
        assertEquals("Alex, Maya and 1 more are typing…", formatTypingLine(listOf("u1", "u2", "u3"), actors))
        assertEquals(
            "Visitor is typing…",
            formatTypingLine(listOf("u1"), actors, labelOverrides = mapOf("u1" to "Visitor")),
        )
        assertEquals(
            "Visitor and Maya are typing…",
            formatTypingLine(listOf("u1", "u2"), actors, labelOverrides = mapOf("u1" to "Visitor", "u2" to "")),
        )

        val typingFrame = AwenSocket.parseFrame(
            """{"op":"ephemeral","type":"typing","channel_id":"ch_1","thread_root_id":"msg_1","actor_id":"act_2","label":"Visitor","ts":1734180002}""",
        )
        assertNotNull(typingFrame)
        assertEquals("typing", typingFrame!!.type)
        assertEquals("ch_1", typingFrame.channelId)
        assertEquals("msg_1", typingFrame.threadRootId)
        assertEquals("act_2", typingFrame.actorId)
        assertEquals("Visitor", typingFrame.label)

        val pWithRole = AgentProfile(actorId = "agt_1", role = "Release watcher", instructions = "Long instructions")
        assertEquals("Release watcher", getAgentRoleSummary(pWithRole))

        val pFromInstructions = AgentProfile(
            actorId = "agt_2",
            instructions = "\n\n  Tracks CI failures and summarizes flaky builds across every repository in the org  \nSecond line",
        )
        val summary = getAgentRoleSummary(pFromInstructions, maxLen = 40)
        assertTrue(summary.endsWith("…"))
        assertTrue(summary.length <= 40)

        assertEquals("Runs on Claude Code", AgentRuntime.displayName("external", "Claude Code"))
        assertEquals("External (MCP / CLI)", AgentRuntime.displayName("external", null))
        assertEquals("Hosted runtime", AgentRuntime.displayName("hosted", ""))

        assertEquals("Approved by Alex", formatApprovalAttribution(MessageApproval("u1", edited = false), actors))
        assertEquals("Approved by Alex (edited)", formatApprovalAttribution(MessageApproval("u1", edited = true), actors))
    }

    @Test
    fun mentionAutocompleteExtractsFiltersAndCompletes() {
        assertNull(extractTrailingMentionQuery("hello world"))
        assertNull(extractTrailingMentionQuery("email@example.com"))
        assertNull(extractTrailingMentionQuery("@scout done"))

        val m1 = extractTrailingMentionQuery("hey @sc")
        assertNotNull(m1)
        assertEquals(4, m1?.startIndex)
        assertEquals("sc", m1?.query)
        assertEquals("hey @scout ", applyMentionCompletion("hey @sc", m1!!, "scout"))

        val scout = actor("agt_1", kind = "agent", handle = "scout", displayName = "Scout")
        val alex = actor("act_1", kind = "human", handle = "alex", displayName = "Alex")
        val revoked = actor("agt_2", kind = "agent", handle = "oldbot", displayName = "Old Bot", status = "revoked")
        val profiles = mapOf(
            "agt_1" to AgentProfile(actorId = "agt_1", instructions = "Monitors deploys and CI pipelines"),
        )

        val byRole = filterMentionCandidates(listOf(alex, scout, revoked), query = "deploy", profilesById = profiles)
        assertEquals(listOf(scout), byRole)

        val allNonRevoked = filterMentionCandidates(listOf(alex, scout, revoked), query = "", profilesById = profiles, excludeActorId = "act_1")
        assertEquals(listOf(scout), allNonRevoked)
    }

    // MARK: - State Reducers

    @Test
    fun reducerHandlesPresencePauseStatusExpiryDraftsAndSuggestions() {
        var st = AgentWorkspaceState()
        val working = AgentStatus(
            actorId = "agt_1",
            channelId = "ch_1",
            state = "working",
            updatedAt = 1000L,
            expiresAt = 1060L,
        )
        val threadStatus = AgentStatus(
            actorId = "agt_1",
            channelId = "ch_1",
            threadRootId = "msg_root",
            state = "replying",
            updatedAt = 1005L,
            expiresAt = 1065L,
        )
        st = AgentStateReducer.applyAgentStatus(st, working, nowUnix = 1010L)
        st = AgentStateReducer.applyAgentStatus(st, threadStatus, nowUnix = 1010L)

        assertEquals(1, st.activeStatusesFor("ch_1", null, nowUnix = 1010L).size)
        assertEquals(1, st.activeStatusesFor("ch_1", "msg_root", nowUnix = 1010L).size)
        assertTrue(st.isAgentWorking("agt_1", nowUnix = 1010L))

        // Expiry prunes statuses
        assertTrue(st.activeStatusesFor("ch_1", null, nowUnix = 1060L).isEmpty())
        val pruned = AgentStateReducer.pruneExpiredStatuses(st, nowUnix = 1070L)
        assertFalse(pruned.isAgentWorking("agt_1", nowUnix = 1070L))

        // Presence pauses agt_1 and clears its live status; records external client
        st = AgentStateReducer.applyPresence(
            st,
            pausedAgentIds = listOf("agt_1"),
            agentClients = mapOf("agt_2" to "Codex"),
        )
        assertTrue(st.isAgentPaused("agt_1"))
        assertFalse(st.isAgentWorking("agt_1", nowUnix = 1010L))
        assertEquals("Codex", st.clientNameFor("agt_2"))

        // Profile update resumes agt_1
        st = AgentStateReducer.applyProfile(st, AgentProfile(actorId = "agt_1", enabled = true))
        assertFalse(st.isAgentPaused("agt_1"))

        // Client updated ephemeral frame clears client name
        st = AgentStateReducer.applyClientUpdated(st, "agt_2", "")
        assertNull(st.clientNameFor("agt_2"))

        // Suggestion lifecycle: pending -> accepted (creates notice) -> cleared when draft arrives
        val sug = AgentSuggestion(
            id = "sug_1",
            channelId = "ch_1",
            agentActorId = "agt_1",
            summary = "Create release summary",
            proposedAction = "Draft notes",
            state = "pending",
            createdAt = 2000L,
        )
        st = AgentStateReducer.upsertSuggestion(st, sug)
        assertEquals(1, st.pendingSuggestionsForChannel("ch_1").size)

        st = AgentStateReducer.resolveSuggestion(st, sug.copy(state = "accepted"), nowUnix = 2010L)
        assertTrue(st.pendingSuggestionsForChannel("ch_1").isEmpty())
        assertEquals(1, st.acceptedSuggestionsFor("ch_1", null).size)

        // Draft arriving from same agent clears accepted suggestion notice
        val draft = AgentDraft(
            id = "drf_1",
            channelId = "ch_1",
            agentActorId = "agt_1",
            body = "Here are the release notes.",
            state = "pending",
            createdAt = 2015L,
        )
        st = AgentStateReducer.upsertDraft(st, draft)
        assertEquals(1, st.pendingDraftsForChannel("ch_1").size)
        assertTrue(st.acceptedSuggestionsFor("ch_1", null).isEmpty())

        st = AgentStateReducer.removeDraft(st, "ch_1", "drf_1")
        assertTrue(st.pendingDraftsForChannel("ch_1").isEmpty())

        // External draft transitions: pending -> sending -> failed stay visible, voided is removed
        val extPending = AgentDraft(
            id = "drf_ext",
            channelId = "ch_1",
            agentActorId = "agt_1",
            body = "External email",
            state = "pending",
            deliveryMode = "external",
            externalRef = "email_1",
            createdAt = 2100L,
        )
        st = AgentStateReducer.upsertDraft(st, extPending)
        val extSending = extPending.copy(state = "sending", resolvedAt = 2110L, edited = true)
        st = AgentStateReducer.upsertDraft(st, extSending)
        assertEquals(1, st.pendingDraftsForChannel("ch_1").size)
        assertEquals("sending", st.pendingDraftsForChannel("ch_1").first().state)
        assertFalse(extSending.isSendingTimedOut(nowUnix = 2150L))
        assertTrue(extSending.isSendingTimedOut(nowUnix = 2175L))

        val extFailed = extSending.copy(state = "failed", deliveryError = "SMTP 550")
        st = AgentStateReducer.upsertDraft(st, extFailed)
        assertEquals(1, st.pendingDraftsForChannel("ch_1").size)
        assertEquals("SMTP 550", st.pendingDraftsForChannel("ch_1").first().deliveryError)

        st = AgentStateReducer.upsertDraft(st, extFailed.copy(state = "voided"))
        assertTrue(st.pendingDraftsForChannel("ch_1").isEmpty())
    }

    @Test
    fun canManageAgentAndResolveDraftPermissions() {
        val owner = actor("u_owner", kind = "human")
        val admin = actor("u_admin", kind = "human")
        val member = actor("u_member", kind = "human")
        val agent = actor("agt_1", kind = "agent", ownerActorId = "u_owner")
        val revokedAgent = agent.copy(status = "revoked")

        val wsMember = Workspace(id = "ws_1", slug = "w", name = "W", role = "member")
        val wsAdmin = wsMember.copy(role = "admin")

        assertTrue(AgentStateReducer.canManageAgent(agent, owner, wsMember))
        assertTrue(AgentStateReducer.canManageAgent(agent, admin, wsAdmin))
        assertFalse(AgentStateReducer.canManageAgent(agent, member, wsMember))
        assertFalse(AgentStateReducer.canManageAgent(revokedAgent, owner, wsAdmin))
        assertFalse(AgentStateReducer.canManageAgent(member, admin, wsAdmin))

        // Reject when caller (`me`) is an agent or revoked human (matches server enforcement)
        val otherAgent = actor("agt_other", kind = "agent")
        val agentOwnedByAgent = actor("agt_sub", kind = "agent", ownerActorId = "agt_other")
        val revokedOwner = owner.copy(status = "revoked")
        assertFalse(AgentStateReducer.canManageAgent(agent, otherAgent, wsAdmin))
        assertFalse(AgentStateReducer.canManageAgent(agentOwnedByAgent, otherAgent, wsAdmin))
        assertFalse(AgentStateReducer.canManageAgent(agent, revokedOwner, wsAdmin))
        assertFalse(AgentStateReducer.canManageAgent(agent, revokedOwner, wsMember))

        assertTrue(AgentStateReducer.canResolveDrafts(member))
        assertFalse(AgentStateReducer.canResolveDrafts(agent))
        assertFalse(AgentStateReducer.canResolveDrafts(null))
    }

    @Test
    fun acceptedSuggestionNoticesMatchThreadScopeStrictly() {
        var st = AgentWorkspaceState()
        val channelSug = AgentSuggestion(
            id = "sug_chan",
            channelId = "ch_1",
            threadRootId = null,
            agentActorId = "agt_1",
            summary = "Post channel update",
            state = "accepted",
            createdAt = 1000L,
        )
        val threadSug = AgentSuggestion(
            id = "sug_thread",
            channelId = "ch_1",
            threadRootId = "msg_root",
            agentActorId = "agt_1",
            summary = "Reply in thread",
            state = "accepted",
            createdAt = 1005L,
        )
        st = AgentStateReducer.resolveSuggestion(st, channelSug, nowUnix = 1010L)
        st = AgentStateReducer.resolveSuggestion(st, threadSug, nowUnix = 1011L)
        assertEquals(1, st.acceptedSuggestionsFor("ch_1", null).size)
        assertEquals(1, st.acceptedSuggestionsFor("ch_1", "msg_root").size)

        // Thread reply must clear only the thread notice, NOT the channel-level notice
        st = AgentStateReducer.clearAcceptedSuggestionsForMessage(
            st,
            channelId = "ch_1",
            authorId = "agt_1",
            threadRootId = "msg_root",
        )
        assertTrue(st.acceptedSuggestionsFor("ch_1", "msg_root").isEmpty())
        assertEquals(1, st.acceptedSuggestionsFor("ch_1", null).size)
        assertEquals("sug_chan", st.acceptedSuggestionsFor("ch_1", null).first().suggestionId)

        // Top-level message must clear only the channel-level notice, NOT a thread-scoped notice
        val threadSug2 = threadSug.copy(id = "sug_thread_2")
        st = AgentStateReducer.resolveSuggestion(st, threadSug2, nowUnix = 1020L)
        st = AgentStateReducer.clearAcceptedSuggestionsForMessage(
            st,
            channelId = "ch_1",
            authorId = "agt_1",
            threadRootId = null,
        )
        assertTrue(st.acceptedSuggestionsFor("ch_1", null).isEmpty())
        assertEquals(1, st.acceptedSuggestionsFor("ch_1", "msg_root").size)
        assertEquals("sug_thread_2", st.acceptedSuggestionsFor("ch_1", "msg_root").first().suggestionId)

        // Thread draft must not clear a channel-level notice (and channel draft must not clear thread notice)
        val channelSug2 = channelSug.copy(id = "sug_chan_2")
        st = AgentStateReducer.resolveSuggestion(st, channelSug2, nowUnix = 1030L)
        val threadDraft = AgentDraft(
            id = "drf_thread",
            channelId = "ch_1",
            threadRootId = "msg_root",
            agentActorId = "agt_1",
            body = "Thread draft",
            state = "pending",
            createdAt = 1035L,
        )
        st = AgentStateReducer.upsertDraft(st, threadDraft)
        assertTrue(st.acceptedSuggestionsFor("ch_1", "msg_root").isEmpty())
        assertEquals(1, st.acceptedSuggestionsFor("ch_1", null).size)
    }

    @Test
    fun duplicateAcceptedSuggestionResolutionDoesNotResurrectClearedNoticeAndIsBounded() {
        var st = AgentWorkspaceState()
        val sug = AgentSuggestion(
            id = "sug_fast",
            channelId = "ch_1",
            agentActorId = "agt_1",
            summary = "Summarize deploy",
            state = "pending",
            createdAt = 2000L,
        )
        st = AgentStateReducer.upsertSuggestion(st, sug)

        // 1. HTTP accept resolves the suggestion and displays the notice
        val accepted = sug.copy(state = "accepted")
        st = AgentStateReducer.resolveSuggestion(st, accepted, nowUnix = 2010L)
        assertEquals(1, st.acceptedSuggestionsFor("ch_1", null).size)
        assertTrue("sug_fast" in st.seenAcceptedSuggestionIds)

        // 2. Fast agent reply arrives and clears the notice before WS event lands
        st = AgentStateReducer.clearAcceptedSuggestionsForMessage(
            st,
            channelId = "ch_1",
            authorId = "agt_1",
            threadRootId = null,
        )
        assertTrue(st.acceptedSuggestionsFor("ch_1", null).isEmpty())

        // 3. WS agent.suggestion_resolved arrives for the same suggestion -> must NOT resurrect notice
        st = AgentStateReducer.resolveSuggestion(st, accepted, nowUnix = 2012L)
        assertTrue(st.acceptedSuggestionsFor("ch_1", null).isEmpty())
        assertTrue("sug_fast" in st.seenAcceptedSuggestionIds)

        // Bounded seenAcceptedSuggestionIds cap (500 entries max, oldest evicted)
        var bounded = AgentWorkspaceState()
        for (i in 0 until 520) {
            bounded = AgentStateReducer.resolveSuggestion(
                bounded,
                sug.copy(id = "sug_$i", state = "accepted"),
                nowUnix = 3000L + i,
            )
        }
        assertEquals(500, bounded.seenAcceptedSuggestionIds.size)
        assertFalse("sug_0" in bounded.seenAcceptedSuggestionIds)
        assertFalse("sug_19" in bounded.seenAcceptedSuggestionIds)
        assertTrue("sug_20" in bounded.seenAcceptedSuggestionIds)
        assertTrue("sug_519" in bounded.seenAcceptedSuggestionIds)
    }

    @Test
    fun clearRevokedActorsRemovesStatusesPausedClientsAndAcceptedNotices() {
        var st = AgentWorkspaceState()
        st = AgentStateReducer.applyAgentStatus(
            st,
            AgentStatus(actorId = "agt_1", channelId = "ch_1", state = "working", updatedAt = 100L, expiresAt = 200L),
            nowUnix = 110L,
        )
        st = AgentStateReducer.applyAgentStatus(
            st,
            AgentStatus(actorId = "agt_2", channelId = "ch_1", state = "thinking", updatedAt = 105L, expiresAt = 205L),
            nowUnix = 110L,
        )
        st = AgentStateReducer.applyPresence(
            st,
            pausedAgentIds = listOf("agt_1", "agt_2"),
            agentClients = mapOf("agt_1" to "Claude Code", "agt_2" to "Codex"),
        )
        // Re-apply statuses after presence cleared paused statuses so we also test status cleanup
        st = AgentStateReducer.applyAgentStatus(
            st,
            AgentStatus(actorId = "agt_1", channelId = "ch_1", state = "working", updatedAt = 120L, expiresAt = 220L),
            nowUnix = 125L,
        )
        st = AgentStateReducer.applyAgentStatus(
            st,
            AgentStatus(actorId = "agt_2", channelId = "ch_1", state = "thinking", updatedAt = 120L, expiresAt = 220L),
            nowUnix = 125L,
        )
        st = AgentStateReducer.resolveSuggestion(
            st,
            AgentSuggestion(id = "sug_a1", channelId = "ch_1", agentActorId = "agt_1", summary = "Task 1", state = "accepted"),
            nowUnix = 130L,
        )
        st = AgentStateReducer.resolveSuggestion(
            st,
            AgentSuggestion(id = "sug_a2", channelId = "ch_1", agentActorId = "agt_2", summary = "Task 2", state = "accepted"),
            nowUnix = 130L,
        )

        st = AgentStateReducer.clearRevokedActors(st, listOf("agt_1"))

        assertFalse(st.isAgentWorking("agt_1", nowUnix = 130L))
        assertTrue(st.isAgentWorking("agt_2", nowUnix = 130L))
        assertFalse("agt_1" in st.pausedAgentIds)
        assertTrue("agt_2" in st.pausedAgentIds)
        assertNull(st.clientNameFor("agt_1"))
        assertEquals("Codex", st.clientNameFor("agt_2"))
        assertEquals(1, st.acceptedSuggestions.size)
        assertEquals("agt_2", st.acceptedSuggestions.first().agentActorId)
    }
}
