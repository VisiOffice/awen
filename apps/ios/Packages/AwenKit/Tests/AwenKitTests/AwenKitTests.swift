import XCTest
@testable import AwenKit

final class AwenKitTests: XCTestCase {
    func testNativeLoginURLBuildsExpectedParams() {
        let base = URL(string: "https://chat.visioffice.app")!
        let url = AwenClient.nativeLoginURL(baseURL: base)
        XCTAssertNotNil(url)
        XCTAssertTrue(url!.absoluteString.contains("/auth/login"))
        XCTAssertTrue(url!.absoluteString.contains("client=native"))
    }

    func testDecodeNativeExchangeResponse() throws {
        let json = """
        {
          "device_token": "awen_dev_abc123",
          "device_token_id": "dtok_01",
          "user": {
            "id": "usr_1",
            "issuer": "https://accounts.visioffice.app",
            "subject": "sub_1",
            "email": "ryan@example.com",
            "display_name": "Ryan"
          },
          "workspaces": [
            {
              "id": "ws_1",
              "slug": "westholme-park",
              "name": "Westholme Park",
              "external_org_id": "org-uuid",
              "role": "owner",
              "created_at": 1700000000
            }
          ]
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(NativeExchangeResponse.self, from: json)
        XCTAssertEqual(decoded.deviceToken, "awen_dev_abc123")
        XCTAssertEqual(decoded.workspaces.first?.slug, "westholme-park")
    }

    func testDecodeAndEncodeActorWithStatusAndDnd() throws {
        let json = """
        {
          "id": "act_1",
          "workspace_id": "ws_1",
          "user_id": "usr_1",
          "kind": "human",
          "handle": "ryan",
          "display_name": "Ryan",
          "avatar_url": "https://cdn.example.com/a.png",
          "status": "active",
          "status_text": "Deep focus",
          "status_emoji": "🎯",
          "dnd_until": 1900000000,
          "created_at": 1700000000
        }
        """.data(using: .utf8)!
        let actor = try JSONDecoder().decode(Actor.self, from: json)
        XCTAssertEqual(actor.statusText, "Deep focus")
        XCTAssertEqual(actor.statusEmoji, "🎯")
        XCTAssertEqual(actor.dndUntil, 1900000000)
        XCTAssertEqual(actor.formattedStatus, "🎯 Deep focus")
        XCTAssertTrue(actor.isDndActive(nowUnix: 1800000000))
        XCTAssertFalse(actor.isDndActive(nowUnix: 1950000000))

        let cleared = actor.updatingStatus(text: "", emoji: "").updatingDnd(until: 0)
        XCTAssertEqual(cleared.formattedStatus, "")
        XCTAssertFalse(cleared.isDndActive(nowUnix: 1800000000))

        let encoded = try JSONEncoder().encode(actor)
        let roundTrip = try JSONDecoder().decode(Actor.self, from: encoded)
        XCTAssertEqual(roundTrip, actor)
    }

    func testDecodeMessageWithThreadMetadataUnfurlsAndPagination() throws {
        let json = """
        {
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
              "last_reply_at": 1700000300,
              "thread_participant_ids": ["act_1", "act_2"],
              "unfurls": [
                {
                  "url": "https://example.com",
                  "title": "Example Domain",
                  "description": "Illustrative examples",
                  "site_name": "Example",
                  "image_url": "https://example.com/og.png"
                }
              ],
              "created_at": 1700000100
            }
          ],
          "has_more": true
        }
        """.data(using: .utf8)!
        let response = try JSONDecoder().decode(MessageListResponse.self, from: json)
        XCTAssertTrue(response.hasMore)
        XCTAssertEqual(response.messages.count, 1)
        let msg = try XCTUnwrap(response.messages.first)
        XCTAssertEqual(msg.alsoSendToChannel, true)
        XCTAssertEqual(msg.lastReplyAt, 1700000300)
        XCTAssertEqual(msg.threadParticipantIds, ["act_1", "act_2"])
        XCTAssertEqual(msg.unfurls?.first?.siteName, "Example")
        XCTAssertEqual(msg.unfurls?.first?.imageUrl, "https://example.com/og.png")

        let dismissed = msg.updatingUnfurls([])
        XCTAssertEqual(dismissed.unfurls?.isEmpty, true)
    }

    func testDecodeSearchHitWithSeq() throws {
        let json = """
        {
          "source": "message",
          "id": "msg_99",
          "channel_id": "ch_1",
          "actor_id": "act_1",
          "snippet": "shipped v0.3.0",
          "seq": 99,
          "created_at": 1700000999
        }
        """.data(using: .utf8)!
        let hit = try JSONDecoder().decode(SearchHit.self, from: json)
        XCTAssertEqual(hit.seq, 99)
        XCTAssertEqual(hit.actorId, "act_1")
        XCTAssertEqual(hit.channelId, "ch_1")
    }

    func testDecodeChannelDetailsThreadsActivityBookmarksModels() throws {
        let pinJson = """
        {
          "workspace_id": "ws_1",
          "channel_id": "ch_1",
          "message_id": "msg_1",
          "pinned_by": "act_1",
          "pinned_at": 1700000500,
          "message": {
            "id": "msg_1",
            "seq": 10,
            "workspace_id": "ws_1",
            "channel_id": "ch_1",
            "author_id": "act_1",
            "body": "Important note",
            "reply_count": 0,
            "created_at": 1700000100
          }
        }
        """.data(using: .utf8)!
        let pin = try JSONDecoder().decode(ChannelPin.self, from: pinJson)
        XCTAssertEqual(pin.messageId, "msg_1")
        XCTAssertEqual(pin.message.body, "Important note")

        let memberJson = """
        {
          "actor": {
            "id": "act_2",
            "workspace_id": "ws_1",
            "kind": "human",
            "handle": "alice",
            "display_name": "Alice",
            "status": "active",
            "created_at": 1700000000
          },
          "role": "admin",
          "joined_at": 1700000050
        }
        """.data(using: .utf8)!
        let member = try JSONDecoder().decode(ChannelMemberInfo.self, from: memberJson)
        XCTAssertEqual(member.actor.handle, "alice")
        XCTAssertEqual(member.role, "admin")

        let threadJson = """
        {
          "root": {
            "id": "msg_1",
            "seq": 10,
            "workspace_id": "ws_1",
            "channel_id": "ch_1",
            "author_id": "act_1",
            "body": "Root post",
            "reply_count": 2,
            "created_at": 1700000100
          },
          "channel_id": "ch_1",
          "channel_name": "general",
          "channel_kind": "public",
          "recent_replies": [],
          "unread": true
        }
        """.data(using: .utf8)!
        let thread = try JSONDecoder().decode(ThreadSummary.self, from: threadJson)
        XCTAssertEqual(thread.channelName, "general")
        XCTAssertTrue(thread.unread)

        let activityJson = """
        {
          "id": "actv_1",
          "kind": "reaction",
          "channel_id": "ch_1",
          "channel_name": "general",
          "channel_kind": "public",
          "actor_id": "act_2",
          "emoji": "🚀",
          "message": {
            "id": "msg_1",
            "seq": 10,
            "workspace_id": "ws_1",
            "channel_id": "ch_1",
            "author_id": "act_1",
            "body": "Shipped",
            "reply_count": 0,
            "created_at": 1700000100
          },
          "created_at": 1700000200
        }
        """.data(using: .utf8)!
        let activity = try JSONDecoder().decode(ActivityItem.self, from: activityJson)
        XCTAssertEqual(activity.kind, "reaction")
        XCTAssertEqual(activity.emoji, "🚀")

        let bookmarkJson = """
        {
          "message_id": "msg_1",
          "channel_id": "ch_1",
          "channel_name": "general",
          "channel_kind": "public",
          "created_at": 1700000300,
          "message": {
            "id": "msg_1",
            "seq": 10,
            "workspace_id": "ws_1",
            "channel_id": "ch_1",
            "author_id": "act_1",
            "body": "Save this",
            "reply_count": 0,
            "created_at": 1700000100
          }
        }
        """.data(using: .utf8)!
        let bookmark = try JSONDecoder().decode(BookmarkItem.self, from: bookmarkJson)
        XCTAssertEqual(bookmark.messageId, "msg_1")
        XCTAssertEqual(bookmark.message.body, "Save this")
    }

    func testDecodeNotifPrefsRemindersScheduledEmojiAndPresence() throws {
        let notifJson = """
        {
          "dnd_until": 1800000000,
          "channels": [
            { "channel_id": "ch_1", "level": "mentions", "updated_at": 1700000100 },
            { "channel_id": "ch_2", "level": "muted", "updated_at": 1700000200 }
          ]
        }
        """.data(using: .utf8)!
        let prefs = try JSONDecoder().decode(NotificationPrefsResponse.self, from: notifJson)
        XCTAssertEqual(prefs.dndUntil, 1800000000)
        XCTAssertEqual(prefs.channels.count, 2)
        XCTAssertEqual(prefs.channels[0].level, .mentions)
        XCTAssertEqual(prefs.channels[1].level, .muted)

        let nullNotifJson = #"{"dnd_until":0,"channels":null}"#.data(using: .utf8)!
        let nullPrefs = try JSONDecoder().decode(NotificationPrefsResponse.self, from: nullNotifJson)
        XCTAssertEqual(nullPrefs.channels, [])

        let reminderJson = """
        {
          "id": "rem_1",
          "workspace_id": "ws_1",
          "channel_id": "ch_1",
          "actor_id": "act_1",
          "text": "Check deploy",
          "remind_at": 1700003600,
          "created_at": 1700000000
        }
        """.data(using: .utf8)!
        let reminder = try JSONDecoder().decode(Reminder.self, from: reminderJson)
        XCTAssertEqual(reminder.text, "Check deploy")
        XCTAssertEqual(reminder.remindAt, 1700003600)

        let schedJson = """
        {
          "id": "sch_1",
          "workspace_id": "ws_1",
          "channel_id": "ch_1",
          "thread_root_id": "msg_0",
          "author_id": "act_1",
          "body": "Morning update",
          "send_at": 1700010000,
          "created_at": 1700000000
        }
        """.data(using: .utf8)!
        let sched = try JSONDecoder().decode(ScheduledMessage.self, from: schedJson)
        XCTAssertEqual(sched.body, "Morning update")
        XCTAssertEqual(sched.threadRootId, "msg_0")

        let emojiJson = """
        {
          "id": "emj_1",
          "workspace_id": "ws_1",
          "shortcode": "ship_it",
          "object_key": "emoji/ship_it.png",
          "image_url": "https://cdn.example.com/ship_it.png",
          "created_by": "act_1",
          "created_at": 1700000000
        }
        """.data(using: .utf8)!
        let emoji = try JSONDecoder().decode(CustomEmoji.self, from: emojiJson)
        XCTAssertEqual(emoji.shortcode, "ship_it")

        let presenceJson = #"{"online_actor_ids":["act_1","act_2"]}"#.data(using: .utf8)!
        let presence = try JSONDecoder().decode(PresenceResponse.self, from: presenceJson)
        XCTAssertEqual(presence.onlineActorIds, ["act_1", "act_2"])

        let nullPresence = try JSONDecoder().decode(PresenceResponse.self, from: #"{"online_actor_ids":null}"#.data(using: .utf8)!)
        XCTAssertEqual(nullPresence.onlineActorIds, [])
    }

    func testDecodeWsPresenceAndEventFrames() throws {
        let presenceFrameJson = """
        {
          "op": "ephemeral",
          "type": "presence.updated",
          "actor_id": "act_2",
          "online": true,
          "payload": {
            "actor_id": "act_2",
            "online": true
          },
          "ts": 1700000123
        }
        """.data(using: .utf8)!
        let frame = try JSONDecoder().decode(WsServerFrame.self, from: presenceFrameJson)
        XCTAssertEqual(frame.op, "ephemeral")
        XCTAssertEqual(frame.type, AwenEventType.presenceUpdated)
        XCTAssertEqual(frame.presenceActorId, "act_2")
        XCTAssertEqual(frame.presenceOnline, true)
        XCTAssertEqual(frame.payload, WsPresencePayload(actorId: "act_2", online: true))

        let topLevelOnlyJson = """
        {
          "op": "ephemeral",
          "type": "presence.updated",
          "actor_id": "act_3",
          "online": false,
          "ts": 1700000200
        }
        """.data(using: .utf8)!
        let topFrame = try JSONDecoder().decode(WsServerFrame.self, from: topLevelOnlyJson)
        XCTAssertEqual(topFrame.presenceActorId, "act_3")
        XCTAssertEqual(topFrame.presenceOnline, false)

        let unfurlEventJson = """
        {
          "op": "event",
          "event": {
            "seq": 55,
            "id": "evt_55",
            "workspace_id": "ws_1",
            "channel_id": "ch_1",
            "actor_id": "act_1",
            "type": "message.unfurls_updated",
            "payload_json": "{\\"message_id\\":\\"msg_1\\",\\"channel_id\\":\\"ch_1\\",\\"unfurls\\":[{\\"url\\":\\"https://awen.dev\\",\\"title\\":\\"Awen\\"}]}",
            "created_at": 1700000500
          }
        }
        """.data(using: .utf8)!
        let evtFrame = try JSONDecoder().decode(WsServerFrame.self, from: unfurlEventJson)
        XCTAssertEqual(evtFrame.event?.type, AwenEventType.messageUnfurlsUpdated)
        let payloadData = try XCTUnwrap(evtFrame.event?.payloadJson.data(using: .utf8))
        let unfurlPayload = try JSONDecoder().decode(WsUnfurlsUpdatedPayload.self, from: payloadData)
        XCTAssertEqual(unfurlPayload.messageId, "msg_1")
        XCTAssertEqual(unfurlPayload.unfurls?.first?.title, "Awen")
    }

    func testSlashCommandParser() {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

        // /status
        XCTAssertEqual(
            SlashCommandParser.parse("/status 🎯 Deep work", now: fixedNow),
            .status(emoji: "🎯", text: "Deep work")
        )
        XCTAssertEqual(
            SlashCommandParser.parse("/status In a meeting", now: fixedNow),
            .status(emoji: "", text: "In a meeting")
        )
        XCTAssertEqual(
            SlashCommandParser.parse("/status clear", now: fixedNow),
            .status(emoji: "", text: "")
        )
        XCTAssertEqual(
            SlashCommandParser.parse("/status", now: fixedNow),
            .status(emoji: "", text: "")
        )

        // /dnd
        XCTAssertEqual(SlashCommandParser.parse("/dnd 30", now: fixedNow), .dnd(minutes: 30))
        XCTAssertEqual(SlashCommandParser.parse("/dnd 45m", now: fixedNow), .dnd(minutes: 45))
        XCTAssertEqual(SlashCommandParser.parse("/dnd 2h", now: fixedNow), .dnd(minutes: 120))
        XCTAssertEqual(SlashCommandParser.parse("/dnd 1d", now: fixedNow), .dnd(minutes: 1440))
        XCTAssertEqual(SlashCommandParser.parse("/dnd off", now: fixedNow), .dnd(minutes: nil))
        XCTAssertEqual(SlashCommandParser.parse("/dnd clear", now: fixedNow), .dnd(minutes: nil))
        XCTAssertEqual(SlashCommandParser.parse("/dnd 0", now: fixedNow), .dnd(minutes: nil))

        // /remind
        XCTAssertEqual(
            SlashCommandParser.parse("/remind 15m check deploy", now: fixedNow),
            .remind(remindAt: 1_700_000_000 + 900, text: "check deploy")
        )
        XCTAssertEqual(
            SlashCommandParser.parse("/remind in 2h review PR", now: fixedNow),
            .remind(remindAt: 1_700_000_000 + 7200, text: "review PR")
        )
        XCTAssertEqual(
            SlashCommandParser.parse("/remind me in 1d to follow up", now: fixedNow),
            .remind(remindAt: 1_700_000_000 + 86400, text: "follow up")
        )
        XCTAssertEqual(
            SlashCommandParser.parse("/remind 1h30m standup", now: fixedNow),
            .remind(remindAt: 1_700_000_000 + 5400, text: "standup")
        )
        XCTAssertEqual(SlashCommandParser.parse("/remind list", now: fixedNow), .remindList)
        XCTAssertEqual(SlashCommandParser.parse("/remind", now: fixedNow), .remindList)

        // /dm
        XCTAssertEqual(
            SlashCommandParser.parse("/dm @alice", now: fixedNow),
            .dm(handles: ["alice"])
        )
        XCTAssertEqual(
            SlashCommandParser.parse("/dm @alice @bob @alice", now: fixedNow),
            .dm(handles: ["alice", "bob"])
        )
        XCTAssertEqual(
            SlashCommandParser.parse("/msg @carol, @dave", now: fixedNow),
            .dm(handles: ["carol", "dave"])
        )

        // Misc & non-commands
        XCTAssertEqual(SlashCommandParser.parse("/shrug done"), .shrug(text: "done"))
        XCTAssertEqual(SlashCommandParser.parse("/topic clear"), .topic(topic: ""))
        XCTAssertEqual(SlashCommandParser.parse("/mute"), .mute)
        XCTAssertEqual(SlashCommandParser.parse("/unmute"), .unmute)
        XCTAssertNil(SlashCommandParser.parse("hello world"))
        XCTAssertNil(SlashCommandParser.parse("/unknowncmd foo"))
    }

    func testURLQueryBuildingForScrollbackJumpAndSearch() throws {
        let base = URL(string: "https://chat.visioffice.app")!
        let client = AwenClient(baseURL: base, token: "awen_dev_tok", workspaceId: "ws_1")

        let beforeURL = try XCTUnwrap(client.messagesURL(channelId: "ch_1", beforeSeq: 120, limit: 50))
        let beforeComps = try XCTUnwrap(URLComponents(url: beforeURL, resolvingAgainstBaseURL: false))
        let beforeMap = Dictionary(uniqueKeysWithValues: (beforeComps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(beforeMap["limit"], "50")
        XCTAssertEqual(beforeMap["before_seq"], "120")
        XCTAssertNil(beforeMap["around_seq"])

        let aroundURL = try XCTUnwrap(client.messagesURL(channelId: "ch_1", aroundSeq: 42, limit: 60))
        let aroundComps = try XCTUnwrap(URLComponents(url: aroundURL, resolvingAgainstBaseURL: false))
        let aroundMap = Dictionary(uniqueKeysWithValues: (aroundComps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(aroundMap["limit"], "60")
        XCTAssertEqual(aroundMap["around_seq"], "42")
        XCTAssertNil(aroundMap["before_seq"])

        let threadURL = try XCTUnwrap(client.messagesURL(channelId: "ch_1", threadRootId: "msg_root", limit: 100))
        let threadComps = try XCTUnwrap(URLComponents(url: threadURL, resolvingAgainstBaseURL: false))
        let threadMap = Dictionary(uniqueKeysWithValues: (threadComps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(threadMap["thread_root_id"], "msg_root")

        let searchURL = try XCTUnwrap(client.searchURL(workspaceId: "ws_1", query: "from:@ryan has:file deploy", channelId: "ch_1"))
        let searchComps = try XCTUnwrap(URLComponents(url: searchURL, resolvingAgainstBaseURL: false))
        let searchMap = Dictionary(uniqueKeysWithValues: (searchComps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(searchMap["q"], "from:@ryan has:file deploy")
        XCTAssertEqual(searchMap["channel_id"], "ch_1")

        let permalink = client.messagePermalink(workspaceSlug: "westholme", channelName: "general", messageId: "msg_42")
        XCTAssertEqual(permalink, "https://chat.visioffice.app/westholme/general?msg=msg_42")

        let autosURL = try XCTUnwrap(client.automationsURL(workspaceId: "ws_1", agentActorId: "agt_1"))
        let autosComps = try XCTUnwrap(URLComponents(url: autosURL, resolvingAgainstBaseURL: false))
        let autosMap = Dictionary(uniqueKeysWithValues: (autosComps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(autosMap["agent_actor_id"], "agt_1")
    }

    func testDecodeAgentProfileAndPatchEncoding() throws {
        let defaultToolsJson = """
        {
          "actor_id": "agt_1",
          "workspace_id": "ws_1",
          "instructions": "Triage customer bugs.\\nAlways ask before escalating.",
          "model": "anthropic/claude-sonnet-4-6",
          "autonomy": "suggest",
          "send_mode": "draft",
          "runtime": "hosted",
          "enabled": true,
          "daily_turn_budget": null,
          "allowed_tools": null,
          "created_at": 1700000000,
          "updated_at": 1700000100
        }
        """.data(using: .utf8)!

        let profile = try JSONDecoder().decode(AgentProfile.self, from: defaultToolsJson)
        XCTAssertEqual(profile.actorId, "agt_1")
        XCTAssertEqual(profile.model, "anthropic/claude-sonnet-4-6")
        XCTAssertEqual(profile.autonomy, "suggest")
        XCTAssertEqual(profile.sendMode, "draft")
        XCTAssertEqual(profile.runtime, "hosted")
        XCTAssertTrue(profile.enabled)
        XCTAssertNil(profile.dailyTurnBudget)
        XCTAssertNil(profile.allowedTools)
        XCTAssertTrue(profile.isUsingDefaultAllowedTools)
        XCTAssertEqual(profile.effectiveAllowedTools, AgentDefaults.defaultAllowedTools)
        XCTAssertEqual(profile.roleSummary, "Triage customer bugs.")

        // Empty array explicitly denies all tools (distinct from null)
        let deniedJson = """
        {
          "actor_id": "agt_2",
          "workspace_id": "ws_1",
          "instructions": "",
          "autonomy": "on_request",
          "send_mode": "direct",
          "runtime": "external",
          "enabled": false,
          "daily_turn_budget": 25,
          "allowed_tools": [],
          "created_at": 1700000000,
          "updated_at": 1700000100
        }
        """.data(using: .utf8)!
        let denied = try JSONDecoder().decode(AgentProfile.self, from: deniedJson)
        XCTAssertNil(denied.model)
        XCTAssertFalse(denied.enabled)
        XCTAssertEqual(denied.dailyTurnBudget, 25)
        XCTAssertEqual(denied.allowedTools, [])
        XCTAssertFalse(denied.isUsingDefaultAllowedTools)
        XCTAssertEqual(denied.effectiveAllowedTools, [])

        // PatchField encodes .clear as explicit JSON null and omits .unchanged
        let patch = AgentProfilePatch(
            instructions: "Updated role",
            model: .clear,
            autonomy: "act",
            enabled: false,
            dailyTurnBudget: .set(50),
            allowedTools: .clear
        )
        let encoded = try JSONEncoder().encode(patch)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(obj["instructions"] as? String, "Updated role")
        XCTAssertEqual(obj["autonomy"] as? String, "act")
        XCTAssertEqual(obj["enabled"] as? Bool, false)
        XCTAssertEqual(obj["daily_turn_budget"] as? Int, 50)
        XCTAssertTrue(obj["model"] is NSNull)
        XCTAssertTrue(obj["allowed_tools"] is NSNull)
        XCTAssertNil(obj["send_mode"])
        XCTAssertNil(obj["runtime"])
    }

    func testDecodeAgentDraftMessageApprovalAndSendResponse() throws {
        let sendRespJson = """
        {
          "draft": {
            "id": "drf_1",
            "workspace_id": "ws_1",
            "channel_id": "ch_1",
            "thread_root_id": "msg_root",
            "agent_actor_id": "agt_1",
            "body": "Proposed reply",
            "state": "edited_sent",
            "resolved_by": "act_human",
            "resolved_at": 1700000500,
            "message_id": "msg_42",
            "created_at": 1700000400
          },
          "message": {
            "id": "msg_42",
            "seq": 42,
            "workspace_id": "ws_1",
            "channel_id": "ch_1",
            "thread_root_id": "msg_root",
            "author_id": "agt_1",
            "body": "Edited reply",
            "reply_count": 0,
            "created_at": 1700000500,
            "approval": {
              "approved_by": "act_human",
              "edited": true,
              "draft_id": "drf_1"
            }
          }
        }
        """.data(using: .utf8)!

        let resp = try JSONDecoder().decode(DraftSendResponse.self, from: sendRespJson)
        XCTAssertEqual(resp.draft.id, "drf_1")
        XCTAssertEqual(resp.draft.state, "edited_sent")
        XCTAssertFalse(resp.draft.isPending)
        XCTAssertEqual(resp.draft.normalizedThreadRootId, "msg_root")
        XCTAssertEqual(resp.message?.approval?.approvedBy, "act_human")
        XCTAssertEqual(resp.message?.approval?.edited, true)
        XCTAssertEqual(resp.message?.approval?.draftId, "drf_1")

        // Preserved across message helper mutations
        let msg = try XCTUnwrap(resp.message)
        let updated = msg.updatingUnfurls([])
        XCTAssertEqual(updated.approval, msg.approval)

        // External draft send response omits message and stays visible while sending/failed
        let extSendingJson = """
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
            "resolved_at": 1700000500,
            "created_at": 1700000400
          }
        }
        """.data(using: .utf8)!
        let extResp = try JSONDecoder().decode(DraftSendResponse.self, from: extSendingJson)
        XCTAssertNil(extResp.message)
        XCTAssertTrue(extResp.draft.isSending)
        XCTAssertTrue(extResp.draft.isVisible)
        XCTAssertEqual(extResp.draft.deliveryMode, "external")
        XCTAssertEqual(extResp.draft.externalRef, "email_99")
        XCTAssertTrue(extResp.draft.edited)
        XCTAssertTrue(extResp.draft.isSendingTimedOut(nowUnix: 1700000565))
        XCTAssertFalse(extResp.draft.isSendingTimedOut(nowUnix: 1700000530))

        let extFailedJson = """
        {
          "id": "drf_ext_1",
          "workspace_id": "ws_1",
          "channel_id": "ch_1",
          "agent_actor_id": "agt_1",
          "body": "External email reply",
          "state": "failed",
          "delivery_mode": "external",
          "delivery_error": "SMTP 550 rejected",
          "created_at": 1700000400
        }
        """.data(using: .utf8)!
        let failedDraft = try JSONDecoder().decode(AgentDraft.self, from: extFailedJson)
        XCTAssertTrue(failedDraft.isFailed)
        XCTAssertTrue(failedDraft.isVisible)
        XCTAssertEqual(failedDraft.deliveryError, "SMTP 550 rejected")
    }

    func testDecodeAgentStatusWsFramesAndPausedPresence() throws {
        let statusFrameJson = """
        {
          "op": "ephemeral",
          "type": "agent.status",
          "channel_id": "ch_1",
          "thread_root_id": "msg_1",
          "actor_id": "agt_1",
          "state": "searching",
          "detail": "Searching messages for 'pricing'",
          "payload": {
            "actor_id": "agt_1",
            "channel_id": "ch_1",
            "thread_root_id": "msg_1",
            "state": "searching",
            "detail": "Searching messages for 'pricing'",
            "updated_at": 1700000100,
            "expires_at": 1700000160
          },
          "ts": 1700000100
        }
        """.data(using: .utf8)!

        let frame = try JSONDecoder().decode(WsServerFrame.self, from: statusFrameJson)
        XCTAssertEqual(frame.op, "ephemeral")
        XCTAssertEqual(frame.type, AwenEventType.agentStatus)
        let st = try XCTUnwrap(frame.resolvedAgentStatus)
        XCTAssertEqual(st.actorId, "agt_1")
        XCTAssertEqual(st.channelId, "ch_1")
        XCTAssertEqual(st.normalizedThreadRootId, "msg_1")
        XCTAssertEqual(st.state, "searching")
        XCTAssertEqual(st.formattedLine(actorDisplayName: "Scout"), "Scout is searching — Searching messages for 'pricing'")
        XCTAssertFalse(st.isIdle)
        XCTAssertFalse(st.isExpired(nowUnix: 1700000150))
        XCTAssertTrue(st.isExpired(nowUnix: 1700000160))

        // Top-level fallback without nested payload
        let topOnlyJson = """
        {
          "op": "ephemeral",
          "type": "agent.status",
          "channel_id": "ch_1",
          "actor_id": "agt_2",
          "state": "thinking",
          "ts": 1700000200
        }
        """.data(using: .utf8)!
        let topFrame = try JSONDecoder().decode(WsServerFrame.self, from: topOnlyJson)
        let topSt = try XCTUnwrap(topFrame.resolvedAgentStatus)
        XCTAssertEqual(topSt.formattedLine(actorDisplayName: "Triage"), "Triage is thinking…")
        XCTAssertNil(topSt.normalizedThreadRootId)

        // Presence with paused_agent_ids
        let presenceJson = #"{"online_actor_ids":["act_1"],"paused_agent_ids":["agt_2"]}"#.data(using: .utf8)!
        let presence = try JSONDecoder().decode(PresenceResponse.self, from: presenceJson)
        XCTAssertEqual(presence.onlineActorIds, ["act_1"])
        XCTAssertEqual(presence.pausedAgentIds, ["agt_2"])
    }

    func testDecodeAgentAutomationAndRunResponse() throws {
        let runJson = """
        {
          "automation": {
            "id": "auto_1",
            "workspace_id": "ws_1",
            "agent_actor_id": "agt_1",
            "schedule": "0 9 * * 1-5",
            "timezone": "America/Chicago",
            "channel_id": "ch_1",
            "prompt": "Post morning standup digest",
            "enabled": true,
            "next_run_at": 1700086400,
            "last_run_at": 1700000000,
            "last_result": "dispatched",
            "created_by": "act_1",
            "created_at": 1699900000,
            "updated_at": 1700000000
          },
          "event": {
            "seq": 88,
            "id": "evt_88",
            "workspace_id": "ws_1",
            "actor_id": "act_1",
            "type": "agent.automation_due",
            "payload_json": "{\\"automation_id\\":\\"auto_1\\",\\"manual\\":true}",
            "created_at": 1700000000
          }
        }
        """.data(using: .utf8)!

        let res = try JSONDecoder().decode(AutomationRunResponse.self, from: runJson)
        XCTAssertEqual(res.automation.id, "auto_1")
        XCTAssertEqual(res.automation.schedule, "0 9 * * 1-5")
        XCTAssertEqual(res.automation.timezone, "America/Chicago")
        XCTAssertEqual(res.automation.lastResult, "dispatched")
        XCTAssertEqual(res.event.type, AwenEventType.agentAutomationDue)
    }

    func testDecodeAgentSuggestionsPerChannelAutonomyProactiveMessageAndRoleField() throws {
        let acceptJson = """
        {
          "suggestion": {
            "id": "sug_1",
            "workspace_id": "ws_1",
            "channel_id": "ch_1",
            "thread_root_id": "msg_10",
            "agent_actor_id": "agt_1",
            "summary": "Check the staging logs for 502 spikes",
            "proposed_action": "Query recent error logs and summarize root cause in this thread.",
            "state": "accepted",
            "resolved_by": "act_human",
            "resolved_at": 1700000500,
            "created_at": 1700000100,
            "expires_at": 1700086500
          }
        }
        """.data(using: .utf8)!
        let acceptResp = try JSONDecoder().decode(SuggestionAcceptResponse.self, from: acceptJson)
        XCTAssertEqual(acceptResp.suggestion.id, "sug_1")
        XCTAssertEqual(acceptResp.suggestion.normalizedThreadRootId, "msg_10")
        XCTAssertEqual(acceptResp.suggestion.state, "accepted")
        XCTAssertFalse(acceptResp.suggestion.isPending)
        XCTAssertEqual(acceptResp.suggestion.resolvedBy, "act_human")
        XCTAssertEqual(acceptResp.suggestion.expiresAt, 1700086500)
        XCTAssertEqual(AwenEventType.agentSuggestion, "agent.suggestion")
        XCTAssertEqual(AwenEventType.agentSuggestionResolved, "agent.suggestion_resolved")

        let autonomyListJson = """
        {
          "agent_actor_id": "agt_1",
          "profile_autonomy": "on_request",
          "overrides": [
            {
              "workspace_id": "ws_1",
              "agent_actor_id": "agt_1",
              "channel_id": "ch_support",
              "autonomy": "suggest",
              "updated_by": "act_owner",
              "updated_at": 1700000200
            }
          ]
        }
        """.data(using: .utf8)!
        let listResp = try JSONDecoder().decode(AgentAutonomyListResponse.self, from: autonomyListJson)
        XCTAssertEqual(listResp.agentActorId, "agt_1")
        XCTAssertEqual(listResp.profileAutonomy, "on_request")
        XCTAssertEqual(listResp.overrides.count, 1)
        XCTAssertEqual(listResp.overrides.first?.channelId, "ch_support")
        XCTAssertEqual(listResp.overrides.first?.autonomy, "suggest")

        let channelAutonomyJson = """
        {
          "agent_actor_id": "agt_1",
          "channel_id": "ch_general",
          "profile_autonomy": "suggest",
          "effective_autonomy": "suggest"
        }
        """.data(using: .utf8)!
        let chAutonomy = try JSONDecoder().decode(ChannelAutonomyResponse.self, from: channelAutonomyJson)
        XCTAssertNil(chAutonomy.override)
        XCTAssertEqual(chAutonomy.profileAutonomy, "suggest")
        XCTAssertEqual(chAutonomy.effectiveAutonomy, "suggest")

        let proactiveMsgJson = """
        {
          "id": "msg_pro_1",
          "seq": 101,
          "workspace_id": "ws_1",
          "channel_id": "ch_1",
          "author_id": "agt_1",
          "body": "Heads up: deploy latency jumped 3x.",
          "reply_count": 0,
          "proactive": true,
          "created_at": 1700000900
        }
        """.data(using: .utf8)!
        let proactiveMsg = try JSONDecoder().decode(Message.self, from: proactiveMsgJson)
        XCTAssertEqual(proactiveMsg.proactive, true)
        XCTAssertEqual(proactiveMsg.updatingUnfurls([]).proactive, true)
        XCTAssertEqual(proactiveMsg.updatingThreadMeta(replyCount: 1, lastReplyAt: 1700000950, threadParticipantIds: nil).proactive, true)

        let profileWithRoleJson = """
        {
          "actor_id": "agt_role",
          "workspace_id": "ws_1",
          "role": "Release manager & QA watcher",
          "instructions": "Longer instructions line here",
          "autonomy": "act",
          "send_mode": "direct",
          "runtime": "hosted",
          "enabled": true,
          "created_at": 1700000000,
          "updated_at": 1700000100
        }
        """.data(using: .utf8)!
        let roleProfile = try JSONDecoder().decode(AgentProfile.self, from: profileWithRoleJson)
        XCTAssertEqual(roleProfile.role, "Release manager & QA watcher")
        XCTAssertEqual(roleProfile.roleSummary, "Release manager & QA watcher")
    }

    func testDecodeThreadScopedTypingFrameWithLabel() throws {
        let threadTypingJson = """
        {
          "op": "ephemeral",
          "type": "typing",
          "channel_id": "ch_1",
          "thread_root_id": "msg_1",
          "actor_id": "act_2",
          "label": "Visitor",
          "ts": 1734180002
        }
        """.data(using: .utf8)!
        let frame = try JSONDecoder().decode(WsServerFrame.self, from: threadTypingJson)
        XCTAssertEqual(frame.op, "ephemeral")
        XCTAssertEqual(frame.type, "typing")
        XCTAssertEqual(frame.channelId, "ch_1")
        XCTAssertEqual(frame.threadRootId, "msg_1")
        XCTAssertEqual(frame.actorId, "act_2")
        XCTAssertEqual(frame.label, "Visitor")
        XCTAssertEqual(frame.ts, 1734180002)

        let channelTypingJson = """
        {
          "op": "ephemeral",
          "type": "typing",
          "channel_id": "ch_1",
          "actor_id": "act_3",
          "ts": 1734180003
        }
        """.data(using: .utf8)!
        let chFrame = try JSONDecoder().decode(WsServerFrame.self, from: channelTypingJson)
        XCTAssertNil(chFrame.threadRootId)
        XCTAssertNil(chFrame.label)
    }

    func testExternalThreadAndInternalNoteDecoding() throws {
        let extRootJson = """
        {
          "id": "msg_ext_1",
          "seq": 201,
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
            "url": "https://chat.visioffice.app/c/12"
          },
          "created_at": 1700001000
        }
        """.data(using: .utf8)!
        let extRoot = try JSONDecoder().decode(Message.self, from: extRootJson)
        XCTAssertEqual(extRoot.externalThread?.app, "chat")
        XCTAssertEqual(extRoot.externalThread?.label, "Chat visitor")
        XCTAssertEqual(extRoot.externalThread?.state, "waiting")
        XCTAssertEqual(extRoot.externalThread?.stateDisplayLabel, "Waiting")
        XCTAssertEqual(extRoot.externalThread?.safeURL?.absoluteString, "https://chat.visioffice.app/c/12")
        XCTAssertEqual(extRoot.updatingUnfurls([]).externalThread?.state, "waiting")
        XCTAssertEqual(extRoot.updatingThreadMeta(replyCount: 2, lastReplyAt: 1700001010, threadParticipantIds: nil).externalThread?.state, "waiting")

        let noteJson = """
        {
          "id": "msg_note_1",
          "seq": 202,
          "workspace_id": "ws_1",
          "channel_id": "ch_1",
          "thread_root_id": "msg_ext_1",
          "author_id": "act_1",
          "body": "Internal check before replying",
          "reply_count": 0,
          "internal": true,
          "created_at": 1700001005
        }
        """.data(using: .utf8)!
        let note = try JSONDecoder().decode(Message.self, from: noteJson)
        XCTAssertEqual(note.internalNote, true)
        XCTAssertEqual(note.threadRootId, "msg_ext_1")
    }
}
