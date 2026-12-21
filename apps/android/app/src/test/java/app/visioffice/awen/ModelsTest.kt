package app.visioffice.awen

import app.visioffice.awen.data.*
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ModelsTest {
    private val json = Json {
        ignoreUnknownKeys = true
        coerceInputValues = true
    }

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

    @Test
    fun decodeActorStatusAndDndFields() {
        val raw = """
            {
              "id": "act_1",
              "workspace_id": "ws_1",
              "kind": "human",
              "handle": "alex",
              "display_name": "Alex Rivera",
              "status": "active",
              "status_text": "Deep focus",
              "status_emoji": "🎯",
              "dnd_until": 1735689600,
              "created_at": 1700000000
            }
        """.trimIndent()
        val actor = json.decodeFromString<Actor>(raw)
        assertEquals("Deep focus", actor.statusText)
        assertEquals("🎯", actor.statusEmoji)
        assertEquals(1735689600L, actor.dndUntil)
        assertFalse(actor.isAgent)
    }

    @Test
    fun decodeMessageListResponseWithUnfurlsAndThreadFields() {
        val raw = """
            {
              "has_more": true,
              "messages": [
                {
                  "id": "msg_1",
                  "seq": 42,
                  "workspace_id": "ws_1",
                  "channel_id": "ch_1",
                  "thread_root_id": "msg_0",
                  "also_send_to_channel": true,
                  "author_id": "act_1",
                  "body": "Check https://example.com",
                  "reply_count": 3,
                  "last_reply_at": 1700000500,
                  "thread_participant_ids": ["act_1", "act_2"],
                  "unfurls": [
                    {
                      "url": "https://example.com",
                      "title": "Example Title",
                      "description": "Preview description",
                      "site_name": "Example",
                      "image_url": "https://example.com/og.png"
                    }
                  ],
                  "created_at": 1700000100
                }
              ]
            }
        """.trimIndent()
        val res = json.decodeFromString<MessageListResponse>(raw)
        assertTrue(res.hasMore)
        assertEquals(1, res.messages.size)
        val msg = res.messages.first()
        assertEquals(42L, msg.seq)
        assertTrue(msg.alsoSendToChannel)
        assertEquals(1700000500L, msg.lastReplyAt)
        assertEquals(listOf("act_1", "act_2"), msg.threadParticipantIds)
        assertEquals(1, msg.unfurls.size)
        assertEquals("Example Title", msg.unfurls.first().title)
        assertEquals("Example", msg.unfurls.first().siteName)
        assertEquals("https://example.com/og.png", msg.unfurls.first().imageUrl)
    }

    @Test
    fun decodeSearchHitWithSeq() {
        val raw = """
            {
              "source": "message",
              "id": "msg_99",
              "channel_id": "ch_2",
              "actor_id": "act_1",
              "snippet": "shipped v0.3.0",
              "seq": 123,
              "created_at": 1700000999
            }
        """.trimIndent()
        val hit = json.decodeFromString<SearchHit>(raw)
        assertEquals("msg_99", hit.id)
        assertEquals(123L, hit.seq)
        assertEquals("act_1", hit.actorId)
    }

    @Test
    fun decodePresenceStarsAndNotificationPrefs() {
        val presence = json.decodeFromString<PresenceResponse>("""{"online_actor_ids":["act_1","act_2"]}""")
        assertEquals(listOf("act_1", "act_2"), presence.onlineActorIds)

        val stars = json.decodeFromString<StarsResponse>("""{"channel_ids":["ch_1","ch_3"]}""")
        assertEquals(listOf("ch_1", "ch_3"), stars.channelIds)

        val prefs = json.decodeFromString<NotificationPrefsResponse>(
            """{"dnd_until":1735700000,"channels":[{"channel_id":"ch_1","level":"mentions","updated_at":1700000100}]}""",
        )
        assertEquals(1735700000L, prefs.dndUntil)
        assertEquals(1, prefs.channels.size)
        assertEquals("ch_1", prefs.channels.first().channelId)
        assertEquals("mentions", prefs.channels.first().level)
    }

    @Test
    fun decodeChannelDetailsResponses() {
        val pinsRes = json.decodeFromString<PinsResponse>(
            """
            {
              "pins": [
                {
                  "workspace_id": "ws_1",
                  "channel_id": "ch_1",
                  "message_id": "msg_1",
                  "pinned_by": "act_1",
                  "pinned_at": 1700000200,
                  "message": {
                    "id": "msg_1",
                    "seq": 10,
                    "workspace_id": "ws_1",
                    "channel_id": "ch_1",
                    "author_id": "act_1",
                    "body": "Important notice"
                  }
                }
              ]
            }
            """.trimIndent(),
        )
        assertEquals(1, pinsRes.pins.size)
        assertEquals("Important notice", pinsRes.pins.first().message.body)

        val membersRes = json.decodeFromString<ChannelMembersResponse>(
            """
            {
              "members": [
                {
                  "actor": {
                    "id": "act_1",
                    "workspace_id": "ws_1",
                    "kind": "human",
                    "handle": "alex",
                    "display_name": "Alex"
                  },
                  "role": "owner",
                  "joined_at": 1700000000
                }
              ]
            }
            """.trimIndent(),
        )
        assertEquals("owner", membersRes.members.first().role)
        assertEquals("alex", membersRes.members.first().actor.handle)

        val filesRes = json.decodeFromString<ChannelFilesResponse>(
            """
            {
              "files": [
                {
                  "id": "att_1",
                  "workspace_id": "ws_1",
                  "channel_id": "ch_1",
                  "uploader_id": "act_1",
                  "object_key": "k/img.png",
                  "filename": "img.png",
                  "mime_type": "image/png",
                  "byte_size": 2048,
                  "download_url": "https://cdn.example.com/img.png"
                }
              ]
            }
            """.trimIndent(),
        )
        assertEquals(1, filesRes.files.size)
        assertTrue(filesRes.files.first().isImage)
    }

    @Test
    fun decodeThreadsActivityBookmarksRemindersScheduledAndEmoji() {
        val threads = json.decodeFromString<ThreadsResponse>(
            """
            {
              "threads": [
                {
                  "root": {"id":"msg_1","seq":5,"workspace_id":"ws_1","channel_id":"ch_1","author_id":"act_1","body":"Root","reply_count":2},
                  "channel_id": "ch_1",
                  "channel_name": "general",
                  "channel_kind": "public",
                  "recent_replies": [
                    {"id":"msg_2","seq":6,"workspace_id":"ws_1","channel_id":"ch_1","thread_root_id":"msg_1","author_id":"act_2","body":"Reply"}
                  ],
                  "unread": true
                }
              ]
            }
            """.trimIndent(),
        )
        assertEquals(1, threads.threads.size)
        assertTrue(threads.threads.first().unread)
        assertEquals("Reply", threads.threads.first().recentReplies.first().body)

        val activity = json.decodeFromString<ActivityResponse>(
            """
            {
              "items": [
                {
                  "id": "actv_1",
                  "kind": "reaction",
                  "channel_id": "ch_1",
                  "channel_name": "general",
                  "channel_kind": "public",
                  "actor_id": "act_2",
                  "emoji": "🔥",
                  "message": {"id":"msg_1","seq":5,"workspace_id":"ws_1","channel_id":"ch_1","author_id":"act_1","body":"Shipped"},
                  "created_at": 1700000300
                }
              ]
            }
            """.trimIndent(),
        )
        assertEquals("🔥", activity.items.first().emoji)

        val bookmarks = json.decodeFromString<BookmarksResponse>(
            """
            {
              "bookmarks": [
                {
                  "message_id": "msg_1",
                  "channel_id": "ch_1",
                  "channel_name": "general",
                  "channel_kind": "public",
                  "created_at": 1700000400,
                  "message": {"id":"msg_1","seq":5,"workspace_id":"ws_1","channel_id":"ch_1","author_id":"act_1","body":"Read later"}
                }
              ]
            }
            """.trimIndent(),
        )
        assertEquals("msg_1", bookmarks.bookmarks.first().messageId)

        val reminders = json.decodeFromString<RemindersResponse>(
            """
            {
              "reminders": [
                {
                  "id": "rem_1",
                  "workspace_id": "ws_1",
                  "channel_id": "ch_1",
                  "actor_id": "act_1",
                  "text": "Check deploy",
                  "remind_at": 1735700000,
                  "created_at": 1735699000
                }
              ]
            }
            """.trimIndent(),
        )
        assertEquals("Check deploy", reminders.reminders.first().text)

        val scheduled = json.decodeFromString<ScheduledMessagesResponse>(
            """
            {
              "scheduled_messages": [
                {
                  "id": "sch_1",
                  "workspace_id": "ws_1",
                  "channel_id": "ch_1",
                  "author_id": "act_1",
                  "body": "Good morning team!",
                  "send_at": 1735730000,
                  "created_at": 1735699000
                }
              ]
            }
            """.trimIndent(),
        )
        assertEquals("Good morning team!", scheduled.scheduledMessages.first().body)

        val emoji = json.decodeFromString<CustomEmojiResponse>(
            """
            {
              "emoji": [
                {
                  "id": "em_1",
                  "workspace_id": "ws_1",
                  "shortcode": "party_parrot",
                  "image_url": "https://cdn.example.com/parrot.gif",
                  "created_by": "act_1",
                  "created_at": 1700000000
                }
              ]
            }
            """.trimIndent(),
        )
        assertEquals("party_parrot", emoji.emoji.first().shortcode)
    }

    @Test
    fun parsePresenceUpdatedWebSocketFrames() {
        val nestedPayloadFrame = AwenSocket.parseFrame(
            """{"op":"ephemeral","type":"presence.updated","actor_id":"act_1","payload":{"actor_id":"act_1","online":true},"ts":1700000100}""",
        )
        assertNotNull(nestedPayloadFrame)
        assertEquals("ephemeral", nestedPayloadFrame?.op)
        assertEquals("presence.updated", nestedPayloadFrame?.type)
        assertEquals("act_1", nestedPayloadFrame?.resolvedPresenceActorId)
        assertEquals(true, nestedPayloadFrame?.resolvedPresenceOnline)

        val topLevelOnlineFrame = AwenSocket.parseFrame(
            """{"op":"ephemeral","type":"presence.updated","actor_id":"act_2","online":false,"ts":1700000200}""",
        )
        assertNotNull(topLevelOnlineFrame)
        assertEquals("act_2", topLevelOnlineFrame?.resolvedPresenceActorId)
        assertEquals(false, topLevelOnlineFrame?.resolvedPresenceOnline)

        val helloFrame = AwenSocket.parseFrame(
            """{"op":"hello","actor_id":"act_9","workspace_id":"ws_1","latest_seq":500}""",
        )
        assertNotNull(helloFrame)
        assertEquals("hello", helloFrame?.op)
        assertEquals("act_9", helloFrame?.actorId)
        assertEquals("ws_1", helloFrame?.workspaceId)
        assertEquals(500L, helloFrame?.latestSeq)
    }

    @Test
    fun decodeExternalThreadAndInternalNote() {
        val extRoot = json.decodeFromString<Message>(
            """
            {
              "id": "msg_ext_1",
              "seq": 100,
              "workspace_id": "ws_1",
              "channel_id": "ch_1",
              "author_id": "agt_1",
              "body": "Visitor asks about SSO",
              "reply_count": 1,
              "external_thread": {
                "app": "chat",
                "channel": "web-widget",
                "label": "Chat visitor",
                "state": "waiting",
                "url": "https://chat.visioffice.app/c/9"
              },
              "created_at": 1700001000
            }
            """.trimIndent(),
        )
        assertNotNull(extRoot.externalThread)
        assertEquals("waiting", extRoot.externalThread?.state)
        assertEquals("Waiting", extRoot.externalThread?.stateDisplayLabel)
        assertEquals("Chat visitor", extRoot.externalThread?.label)
        assertEquals("https://chat.visioffice.app/c/9", extRoot.externalThread?.safeUrl)
        assertFalse(extRoot.internal)

        val note = json.decodeFromString<Message>(
            """
            {
              "id": "msg_note_1",
              "seq": 101,
              "workspace_id": "ws_1",
              "channel_id": "ch_1",
              "thread_root_id": "msg_ext_1",
              "author_id": "act_1",
              "body": "Internal check before replying",
              "internal": true,
              "created_at": 1700001005
            }
            """.trimIndent(),
        )
        assertTrue(note.internal)
        assertEquals("msg_ext_1", note.threadRootId)
    }
}
