#+test
package client

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "awen:httpclient"
import "awen:protocol"

@(test)
test_native_auth_urls_and_slash_commands :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	login_url := native_login_url("https://chat.visioffice.app/")
	testing.expect(t, strings.has_prefix(login_url, "https://chat.visioffice.app/auth/login?client=native&native_redirect="))

	code, ok := parse_auth_callback_code("awen://auth/callback?code=otc_secret_123&extra=1")
	testing.expect(t, ok)
	testing.expect_value(t, code, "otc_secret_123")

	lb_code, lb_ok := parse_auth_callback_code("http://127.0.0.1:43210/auth/callback?code=otc_loopback_456")
	testing.expect(t, lb_ok)
	testing.expect_value(t, lb_code, "otc_loopback_456")

	_, bad := parse_auth_callback_code("https://evil.example/?code=nope")
	testing.expect(t, !bad)

	parsed, pok := parse_slash_command("  /Topic  Release prep for v0.18  ")
	testing.expect(t, pok)
	testing.expect_value(t, parsed.command, "topic")
	testing.expect_value(t, parsed.args, "Release prep for v0.18")

	matches := match_slash_autocomplete("/sy")
	testing.expect_value(t, len(matches), 1)
	testing.expect_value(t, matches[0].name, "sync")

	alias_matches := match_slash_autocomplete("/ja")
	testing.expect_value(t, len(alias_matches), 1)
	testing.expect_value(t, alias_matches[0].name, "sync")

	all_matches := match_slash_autocomplete("/")
	testing.expect_value(t, len(all_matches), len(SLASH_COMMANDS))

	d1, ok1 := parse_duration_secs("15m")
	testing.expect(t, ok1)
	testing.expect_value(t, d1, i64(900))
	d2, ok2 := parse_duration_secs("2h")
	testing.expect(t, ok2)
	testing.expect_value(t, d2, i64(7200))
	d3, ok3 := parse_duration_secs("1d")
	testing.expect(t, ok3)
	testing.expect_value(t, d3, i64(86400))
	_, ok_bad := parse_duration_secs("abc")
	testing.expect(t, !ok_bad)

	rem_matches := match_slash_autocomplete("/reminder")
	testing.expect_value(t, len(rem_matches), 1)
	testing.expect_value(t, rem_matches[0].name, "remind")
}

@(test)
test_slash_command_arg_parsers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// /channel
	ch_name, ch_kind, ch_ok := parse_channel_args("design")
	testing.expect(t, ch_ok)
	testing.expect_value(t, ch_name, "design")
	testing.expect_value(t, ch_kind, "public")

	ch_name2, ch_kind2, ch_ok2 := parse_channel_args(" #Release Prep  private ")
	testing.expect(t, ch_ok2)
	testing.expect_value(t, ch_name2, "release-prep")
	testing.expect_value(t, ch_kind2, "private")

	ch_name3, ch_kind3, ch_ok3 := parse_channel_args("ops_team --private")
	testing.expect(t, ch_ok3)
	testing.expect_value(t, ch_name3, "ops_team")
	testing.expect_value(t, ch_kind3, "private")

	_, _, ch_bad := parse_channel_args("   ")
	testing.expect(t, !ch_bad)
	_, _, ch_bad2 := parse_channel_args("###")
	testing.expect(t, !ch_bad2)

	// /topic
	top1, top_ok1 := parse_topic_args("  Ship v0.18 today  ")
	testing.expect(t, top_ok1)
	testing.expect_value(t, top1, "Ship v0.18 today")

	top2, top_ok2 := parse_topic_args("CLEAR")
	testing.expect(t, top_ok2)
	testing.expect_value(t, top2, "")

	_, top_bad := parse_topic_args("   ")
	testing.expect(t, !top_bad)

	// /rename
	ren1, ren_ok1 := parse_rename_args(" #New Release! ")
	testing.expect(t, ren_ok1)
	testing.expect_value(t, ren1, "new-release-")

	_, ren_bad := parse_rename_args("#")
	testing.expect(t, !ren_bad)

	// /open & /join
	open1, open_ok1 := parse_open_channel_args(" #General ")
	testing.expect(t, open_ok1)
	testing.expect_value(t, open1, "general")

	open2, open_ok2 := parse_open_channel_args("eng-ops")
	testing.expect(t, open_ok2)
	testing.expect_value(t, open2, "eng-ops")

	_, open_bad := parse_open_channel_args(" # ")
	testing.expect(t, !open_bad)

	// /remind & /reminder
	r_secs1, r_txt1, r_ok1 := parse_remind_args("15m check deploy")
	testing.expect(t, r_ok1)
	testing.expect_value(t, r_secs1, i64(900))
	testing.expect_value(t, r_txt1, "check deploy")

	r_secs2, r_txt2, r_ok2 := parse_remind_args("me in 2h review PR #42")
	testing.expect(t, r_ok2)
	testing.expect_value(t, r_secs2, i64(7200))
	testing.expect_value(t, r_txt2, "review PR #42")

	r_secs3, r_txt3, r_ok3 := parse_remind_args("1d standup notes")
	testing.expect(t, r_ok3)
	testing.expect_value(t, r_secs3, i64(86400))
	testing.expect_value(t, r_txt3, "standup notes")

	_, _, r_bad1 := parse_remind_args("15m")
	testing.expect(t, !r_bad1)
	_, _, r_bad2 := parse_remind_args("soon check deploy")
	testing.expect(t, !r_bad2)

	testing.expect_value(t, format_duration_short(900), "15m")
	testing.expect_value(t, format_duration_short(7200), "2h")
	testing.expect_value(t, format_duration_short(86400), "1d")
	testing.expect_value(t, format_duration_short(45), "45s")

	// /agent
	ah1, ad1, aok1 := parse_agent_args("@CI-Bot  Release Runner ")
	testing.expect(t, aok1)
	testing.expect_value(t, ah1, "ci-bot")
	testing.expect_value(t, ad1, "Release Runner")

	ah2, ad2, aok2 := parse_agent_args("triage.bot")
	testing.expect(t, aok2)
	testing.expect_value(t, ah2, "triage.bot")
	testing.expect_value(t, ad2, "triage.bot")

	_, _, abad1 := parse_agent_args("")
	testing.expect(t, !abad1)
	_, _, abad2 := parse_agent_args("@")
	testing.expect(t, !abad2)

	// /who formatting
	actors := []protocol.Actor{
		{id = "a1", kind = "human", handle = "alice", status = "active"},
		{id = "a2", kind = "human", handle = "bob", status = "active"},
		{id = "a3", kind = "agent", handle = "helper", status = "active"},
		{id = "a4", kind = "agent", handle = "oldbot", status = "revoked"},
	}
	online := make(map[string]bool, 2, context.temp_allocator)
	online["a1"] = true
	online["a3"] = true

	who := format_who_summary(actors, online, max_handles = 8)
	testing.expect_value(t, who, "Online 2/3 (2 people, 1 agent): ●@alice ●@helper[AI] @bob")

	who_trunc := format_who_summary(actors, online, max_handles = 2)
	testing.expect_value(t, who_trunc, "Online 2/3 (2 people, 1 agent): ●@alice ●@helper[AI] +1 more")

	who_empty := format_who_summary(nil, online)
	testing.expect_value(t, who_empty, "No workspace members loaded")
}

@(test)
test_state_apply_ws_events :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	st: Client_State
	state_init(&st)
	defer state_destroy(&st)
	st.active_channel_id = "ch_1"

	// 1. channel.created
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":1,"id":"ev1","workspace_id":"ws1","channel_id":"ch_2","actor_id":"a1","type":"channel.created","payload_json":"{\"id\":\"ch_2\",\"workspace_id\":\"ws1\",\"kind\":\"public\",\"name\":\"ops\",\"topic\":\"\"}","created_at":1}}`)
	testing.expect_value(t, len(st.channels), 1)
	testing.expect_value(t, st.channels[0].name, "ops")

	// 2. channel.updated (rename + topic)
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":2,"id":"ev2","workspace_id":"ws1","channel_id":"ch_2","actor_id":"a1","type":"channel.updated","payload_json":"{\"id\":\"ch_2\",\"workspace_id\":\"ws1\",\"kind\":\"public\",\"name\":\"release\",\"topic\":\"Ship it\"}","created_at":2}}`)
	testing.expect_value(t, st.channels[0].name, "release")
	testing.expect_value(t, st.channels[0].topic, "Ship it")

	// 3. message.created in non-active channel increments unread_count
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":3,"id":"ev3","workspace_id":"ws1","channel_id":"ch_2","actor_id":"a2","type":"message.created","payload_json":"{\"id\":\"m1\",\"seq\":3,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_2\",\"author_id\":\"a2\",\"body\":\"Hello Dagda\"}","created_at":3}}`)
	testing.expect_value(t, len(st.messages_by_channel["ch_2"]), 1)
	testing.expect_value(t, st.unread_by_channel["ch_2"], 1)

	// 4. reaction.added + reaction.removed
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":4,"id":"ev4","workspace_id":"ws1","channel_id":"ch_2","actor_id":"a1","type":"reaction.added","payload_json":"{\"message_id\":\"m1\",\"actor_id\":\"a1\",\"emoji\":\"🚀\",\"created_at\":4}","created_at":4}}`)
	testing.expect_value(t, len(st.reactions_by_msg["m1"]), 1)
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":5,"id":"ev5","workspace_id":"ws1","channel_id":"ch_2","actor_id":"a1","type":"reaction.removed","payload_json":"{\"message_id\":\"m1\",\"actor_id\":\"a1\",\"emoji\":\"🚀\",\"created_at\":5}","created_at":5}}`)
	testing.expect_value(t, len(st.reactions_by_msg["m1"]), 0)

	// 5. presence.updated ephemeral + actor.status_updated + muted unread filtering
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"presence.updated","actor_id":"a2","online":true,"payload":{"actor_id":"a2","online":true},"ts":6}`)
	testing.expect(t, st.online_actor_ids["a2"])
	testing.expect_value(t, state_total_unread(&st), 1)
	st.notif_level_by_channel["ch_2"] = "muted"
	testing.expect_value(t, state_total_unread(&st), 0)
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"presence.updated","actor_id":"a2","online":false,"payload":{"actor_id":"a2","online":false},"ts":7}`)
	testing.expect(t, !st.online_actor_ids["a2"])

	// 6. message.updated updates body and edited_at; message.deleted removes message
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":6,"id":"ev6","workspace_id":"ws1","channel_id":"ch_2","actor_id":"a2","type":"message.updated","payload_json":"{\"id\":\"m1\",\"seq\":3,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_2\",\"author_id\":\"a2\",\"body\":\"Hello Dagda (edited)\",\"edited_at\":55}","created_at":6}}`)
	testing.expect_value(t, len(st.messages_by_channel["ch_2"]), 1)
	testing.expect_value(t, st.messages_by_channel["ch_2"][0].body, "Hello Dagda (edited)")
	testing.expect_value(t, st.messages_by_channel["ch_2"][0].edited_at, i64(55))
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":7,"id":"ev7","workspace_id":"ws1","channel_id":"ch_2","actor_id":"a2","type":"message.deleted","payload_json":"{\"message_id\":\"m1\",\"channel_id\":\"ch_2\"}","created_at":7}}`)
	testing.expect_value(t, len(st.messages_by_channel["ch_2"]), 0)

	// 7. channel.updated with archived_at removes channel
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":8,"id":"ev8","workspace_id":"ws1","channel_id":"ch_2","actor_id":"a1","type":"channel.updated","payload_json":"{\"id\":\"ch_2\",\"workspace_id\":\"ws1\",\"kind\":\"public\",\"name\":\"release\",\"topic\":\"Ship it\",\"archived_at\":999}","created_at":8}}`)
	testing.expect_value(t, len(st.channels), 0)
	testing.expect(t, state_version(&st) >= 8)
}

@(test)
test_state_ws_parity_unfurls_pins_reminders_emoji_members :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	st: Client_State
	state_init(&st)
	defer state_destroy(&st)

	st.me = protocol.Actor{id = "a_me", handle = "ryan", display_name = "Ryan"}
	st.has_me = true
	append(&st.actors, st.me)
	append(&st.actors, protocol.Actor{id = "a_alice", handle = "alice", display_name = "Alice"})
	append(&st.channels, protocol.Channel{id = "ch_gen", workspace_id = "ws1", kind = "public", name = "general"})
	append(&st.channels, protocol.Channel{id = "ch_priv", workspace_id = "ws1", kind = "private", name = "secret"})
	st.active_channel_id = "ch_priv"

	// Seed a root message and a thread reply in ch_priv.
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":10,"id":"e10","workspace_id":"ws1","channel_id":"ch_priv","actor_id":"a_alice","type":"message.created","payload_json":"{\"id\":\"m_root\",\"seq\":10,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_priv\",\"author_id\":\"a_alice\",\"body\":\"Check https://awen.dev\"}","created_at":10}}`)
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":11,"id":"e11","workspace_id":"ws1","channel_id":"ch_priv","actor_id":"a_alice","type":"message.created","payload_json":"{\"id\":\"m_rep\",\"seq\":11,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_priv\",\"thread_root_id\":\"m_root\",\"author_id\":\"a_alice\",\"body\":\"Reply link https://odin-lang.org\"}","created_at":11}}`)

	// 1. channel.pin_added + channel.pin_removed
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":12,"id":"e12","workspace_id":"ws1","channel_id":"ch_priv","actor_id":"a_alice","type":"channel.pin_added","payload_json":"{\"workspace_id\":\"ws1\",\"channel_id\":\"ch_priv\",\"message_id\":\"m_root\",\"pinned_by\":\"a_alice\",\"pinned_at\":12,\"message\":{\"id\":\"m_root\",\"seq\":10,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_priv\",\"author_id\":\"a_alice\",\"body\":\"Check https://awen.dev\"}}","created_at":12}}`)
	testing.expect_value(t, len(st.pins_by_channel["ch_priv"]), 1)
	testing.expect_value(t, st.pins_by_channel["ch_priv"][0].message_id, "m_root")

	// 2. message.unfurls_updated updates channel message, pinned copy, and thread reply
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":13,"id":"e13","workspace_id":"ws1","channel_id":"ch_priv","actor_id":"a_alice","type":"message.unfurls_updated","payload_json":"{\"message_id\":\"m_root\",\"channel_id\":\"ch_priv\",\"unfurls\":[{\"url\":\"https://awen.dev\",\"title\":\"Awen Chat\",\"site_name\":\"awen.dev\"}]}","created_at":13}}`)
	testing.expect_value(t, len(st.messages_by_channel["ch_priv"][0].unfurls), 1)
	testing.expect_value(t, st.messages_by_channel["ch_priv"][0].unfurls[0].title, "Awen Chat")
	testing.expect_value(t, len(st.pins_by_channel["ch_priv"][0].message.unfurls), 1)

	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":14,"id":"e14","workspace_id":"ws1","channel_id":"ch_priv","actor_id":"a_alice","type":"message.unfurls_updated","payload_json":"{\"message_id\":\"m_rep\",\"channel_id\":\"ch_priv\",\"unfurls\":[{\"url\":\"https://odin-lang.org\",\"title\":\"Odin\"}]}","created_at":14}}`)
	testing.expect_value(t, len(st.thread_messages_by_root["m_root"][0].unfurls), 1)
	testing.expect_value(t, st.thread_messages_by_root["m_root"][0].unfurls[0].title, "Odin")

	// Dismissing unfurls clears the slice
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":15,"id":"e15","workspace_id":"ws1","channel_id":"ch_priv","actor_id":"a_me","type":"message.unfurls_updated","payload_json":"{\"message_id\":\"m_root\",\"channel_id\":\"ch_priv\",\"unfurls\":[]}","created_at":15}}`)
	testing.expect_value(t, len(st.messages_by_channel["ch_priv"][0].unfurls), 0)

	// Remove pin live
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":16,"id":"e16","workspace_id":"ws1","channel_id":"ch_priv","actor_id":"a_alice","type":"channel.pin_removed","payload_json":"{\"workspace_id\":\"ws1\",\"channel_id\":\"ch_priv\",\"message_id\":\"m_root\",\"pinned_by\":\"a_alice\",\"pinned_at\":12}","created_at":16}}`)
	testing.expect_value(t, len(st.pins_by_channel["ch_priv"]), 0)

	// 3. reminder.triggered surfaces via notification_seq/title/body and ignores other actors
	prev_seq := st.notification_seq
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":17,"id":"e17","workspace_id":"ws1","channel_id":"ch_priv","actor_id":"a_alice","type":"reminder.triggered","payload_json":"{\"id\":\"rem_other\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch_priv\",\"actor_id\":\"a_alice\",\"text\":\"Not for me\",\"remind_at\":17}","created_at":17}}`)
	testing.expect_value(t, st.notification_seq, prev_seq)

	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":18,"id":"e18","workspace_id":"ws1","channel_id":"ch_priv","actor_id":"a_me","type":"reminder.triggered","payload_json":"{\"id\":\"rem_1\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch_priv\",\"actor_id\":\"a_me\",\"text\":\"Ship desktop v0.18\",\"remind_at\":18}","created_at":18}}`)
	testing.expect_value(t, st.notification_seq, prev_seq + 1)
	testing.expect(t, strings.contains(st.notification_title, "Reminder"))
	testing.expect(t, strings.contains(st.notification_title, "#secret"))
	testing.expect_value(t, st.notification_body, "Ship desktop v0.18")
	testing.expect_value(t, st.notification_channel_id, "ch_priv")

	// 4. workspace.emoji_added + workspace.emoji_removed (by shortcode and by id)
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":19,"id":"e19","workspace_id":"ws1","channel_id":"","actor_id":"a_me","type":"workspace.emoji_added","payload_json":"{\"id\":\"emj_1\",\"workspace_id\":\"ws1\",\"shortcode\":\"party_parrot\",\"image_url\":\"https://cdn.example/parrot.gif\",\"created_by\":\"a_me\",\"created_at\":19}","created_at":19}}`)
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":20,"id":"e20","workspace_id":"ws1","channel_id":"","actor_id":"a_me","type":"workspace.emoji_added","payload_json":"{\"id\":\"emj_2\",\"workspace_id\":\"ws1\",\"shortcode\":\"shipit\",\"image_url\":\"https://cdn.example/shipit.png\",\"created_by\":\"a_me\",\"created_at\":20}","created_at":20}}`)
	testing.expect_value(t, len(st.custom_emoji), 2)
	testing.expect_value(t, st.custom_emoji["party_parrot"].id, "emj_1")

	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":21,"id":"e21","workspace_id":"ws1","channel_id":"","actor_id":"a_me","type":"workspace.emoji_removed","payload_json":"{\"id\":\"emj_1\",\"workspace_id\":\"ws1\",\"shortcode\":\"party_parrot\"}","created_at":21}}`)
	testing.expect_value(t, len(st.custom_emoji), 1)
	testing.expect(t, !("party_parrot" in st.custom_emoji))

	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":22,"id":"e22","workspace_id":"ws1","channel_id":"","actor_id":"a_me","type":"workspace.emoji_removed","payload_json":"{\"id\":\"emj_2\"}","created_at":22}}`)
	testing.expect_value(t, len(st.custom_emoji), 0)

	// 5. actor.status_updated & actor.dnd_updated with server's actor_id payload field
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":23,"id":"e23","workspace_id":"ws1","channel_id":"","actor_id":"a_me","type":"actor.status_updated","payload_json":"{\"actor_id\":\"a_me\",\"status_text\":\"In focus\",\"status_emoji\":\"🎧\"}","created_at":23}}`)
	testing.expect_value(t, st.me.status_text, "In focus")
	testing.expect_value(t, st.me.status_emoji, "🎧")

	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":24,"id":"e24","workspace_id":"ws1","channel_id":"","actor_id":"a_me","type":"actor.dnd_updated","payload_json":"{\"actor_id\":\"a_me\",\"dnd_until\":9999999}","created_at":24}}`)
	testing.expect_value(t, st.dnd_until, i64(9999999))

	// 6. member.joined (unknown actor flags refresh) & channel.member_removed for me removes channel & falls back to general
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":25,"id":"e25","workspace_id":"ws1","channel_id":"ch_priv","actor_id":"a_alice","type":"member.joined","payload_json":"{\"channel_id\":\"ch_priv\",\"actor_id\":\"a_bob\",\"role\":\"member\"}","created_at":25}}`)
	testing.expect(t, st.pending_actors_refresh)

	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":26,"id":"e26","workspace_id":"ws1","channel_id":"ch_priv","actor_id":"a_alice","type":"channel.member_removed","payload_json":"{\"channel_id\":\"ch_priv\",\"actor_id\":\"a_me\"}","created_at":26}}`)
	testing.expect_value(t, len(st.channels), 1)
	testing.expect_value(t, st.channels[0].id, "ch_gen")
	testing.expect_value(t, st.active_channel_id, "ch_gen")
}

@(test)
test_state_typing_tracking_and_expiry :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	st: Client_State
	state_init(&st)
	defer state_destroy(&st)

	st.me = protocol.Actor{id = "a_me", handle = "ryan", display_name = "Ryan"}
	st.has_me = true

	now := protocol.now_unix()

	// Own typing events must be excluded.
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"typing","channel_id":"ch_1","actor_id":"a_me","ts":100}`)
	typers0 := state_active_typers(&st, "ch_1", now)
	testing.expect_value(t, len(typers0), 0)

	// Receive typing from two peers (both "typing" and "typing.start").
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"typing","channel_id":"ch_1","actor_id":"a_alice","ts":101}`)
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"typing.start","channel_id":"ch_1","actor_id":"a_bob","ts":102}`)
	typers1 := state_active_typers(&st, "ch_1", now)
	testing.expect_value(t, len(typers1), 2)

	// Sending a message immediately clears that author's typing state.
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":1,"id":"ev1","workspace_id":"ws1","channel_id":"ch_1","actor_id":"a_alice","type":"message.created","payload_json":"{\"id\":\"m1\",\"seq\":1,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_1\",\"author_id\":\"a_alice\",\"body\":\"Done typing!\"}","created_at":103}}`)
	typers2 := state_active_typers(&st, "ch_1", now)
	testing.expect_value(t, len(typers2), 1)
	testing.expect_value(t, typers2[0], "a_bob")

	// After >5s TTL, state_active_typers prunes remaining expired entries.
	typers3 := state_active_typers(&st, "ch_1", now + TYPING_TTL_SECONDS + 1)
	testing.expect_value(t, len(typers3), 0)

	// state_prune_expired_typers returns true only when entries actually expire.
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"typing","channel_id":"ch_2","actor_id":"a_carol","ts":104}`)
	testing.expect(t, !state_prune_expired_typers(&st, now))
	testing.expect(t, state_prune_expired_typers(&st, now + TYPING_TTL_SECONDS + 2))
	testing.expect(t, !state_prune_expired_typers(&st, now + TYPING_TTL_SECONDS + 3))

	// Unread divider clear helper + auto-clear on own message.created.
	st.channel_unread_divider_seq["ch_1"] = 5
	state_clear_unread_divider(&st, "ch_1")
	testing.expect(t, !("ch_1" in st.channel_unread_divider_seq))

	st.channel_unread_divider_seq["ch_1"] = 7
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":8,"id":"ev8","workspace_id":"ws1","channel_id":"ch_1","actor_id":"a_me","type":"message.created","payload_json":"{\"id\":\"m8\",\"seq\":8,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_1\",\"author_id\":\"a_me\",\"body\":\"My reply\"}","created_at":105}}`)
	testing.expect(t, !("ch_1" in st.channel_unread_divider_seq))
}

@(private)
Mock_WS_Server :: struct {
	listen_sock: net.TCP_Socket,
	bound_port:  int,
	running:     bool,
	got_sub:     bool,
	got_typing:  bool,
	thr:         ^thread.Thread,
}

@(private)
mock_ws_server_loop :: proc(ms: ^Mock_WS_Server) {
	defer free_all(context.temp_allocator)
	sock, _, err := net.accept_tcp(ms.listen_sock)
	if err != nil {
		return
	}
	defer net.close(sock)

	// Read HTTP upgrade request
	buf: [2048]byte
	n, rerr := net.recv_tcp(sock, buf[:])
	if rerr != nil || n <= 0 {
		return
	}
	req_text := string(buf[:n])
	ws_key := ""
	for line in strings.split(req_text, "\r\n", context.temp_allocator) {
		if strings.has_prefix(strings.to_lower(line, context.temp_allocator), "sec-websocket-key:") {
			ws_key = strings.trim_space(line[len("sec-websocket-key:"):])
		}
	}
	accept := protocol.compute_ws_accept(ws_key, context.temp_allocator)
	resp := fmt.tprintf(
		"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n",
		accept,
	)
	_ = protocol.send_all(sock, transmute([]byte)resp)

	// Read client's subscribe frame
	if f, ok := protocol.read_ws_frame(sock, context.temp_allocator); ok {
		if strings.contains(string(f.payload), `"op":"subscribe"`) {
			sync.atomic_store(&ms.got_sub, true)
		}
	}

	// Push a live message.created event down to WS_Client
	evt_json := `{"op":"event","event":{"seq":9,"id":"ev9","workspace_id":"ws1","channel_id":"ch_live","actor_id":"a9","type":"message.created","payload_json":"{\"id\":\"m_live\",\"seq\":9,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_live\",\"author_id\":\"a9\",\"body\":\"Live over libcurl WS\"}","created_at":9}}`
	out_frame := protocol.encode_ws_frame(.Text, transmute([]byte)evt_json, nil, context.temp_allocator)
	_ = protocol.send_all(sock, out_frame)

	// Wait for client's typing frame
	for sync.atomic_load(&ms.running) {
		f2, ok2 := protocol.read_ws_frame(sock, context.temp_allocator)
		if !ok2 || f2.opcode == .Close {
			break
		}
		if strings.contains(string(f2.payload), `"op":"typing"`) && strings.contains(string(f2.payload), `"channel_id":"ch_live"`) {
			sync.atomic_store(&ms.got_typing, true)
			break
		}
	}

	for sync.atomic_load(&ms.running) {
		time.sleep(20 * time.Millisecond)
	}
}

@(test)
test_ws_client_live_handshake_subscribe_and_event_delivery :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ms := new(Mock_WS_Server)
	defer free(ms)
	lsock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ms.listen_sock = lsock
	bep, _ := net.bound_endpoint(lsock)
	ms.bound_port = bep.port
	ms.running = true
	ms.thr = thread.create_and_start_with_poly_data(ms, mock_ws_server_loop)
	defer {
		sync.atomic_store(&ms.running, false)
		_ = net.shutdown(ms.listen_sock, .Both)
		net.close(ms.listen_sock)
		thread.join(ms.thr)
		thread.destroy(ms.thr)
	}

	st := new(Client_State)
	state_init(st)
	defer {
		state_destroy(st)
		free(st)
	}

	on_status :: proc(ud: rawptr, status: WS_Status) {
		state_set_ws_status(cast(^Client_State)ud, status)
	}
	on_frame :: proc(ud: rawptr, text: string) {
		state_apply_ws_frame(cast(^Client_State)ud, text)
	}

	ws := new(WS_Client)
	defer free(ws)
	ws_client_init(
		ws,
		fmt.tprintf("http://127.0.0.1:%d", ms.bound_port),
		"awen_dev_test",
		"ws1",
		st,
		on_status,
		on_frame,
	)
	ws_client_subscribe(ws, {"ch_live"})
	ws_client_start(ws)
	defer ws_client_stop(ws)

	got_msg := false
	for _ in 0 ..< 100 {
		sync.mutex_lock(&st.mu)
		if list, has := st.messages_by_channel["ch_live"]; has && len(list) == 1 && list[0].body == "Live over libcurl WS" {
			got_msg = true
		}
		sync.mutex_unlock(&st.mu)
		if got_msg {
			break
		}
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, sync.atomic_load(&ms.got_sub), "server should receive client subscribe frame")
	testing.expect(t, got_msg, "Client_State must receive live WS message.created event")

	ws_client_send_typing(ws, "ch_live")
	for _ in 0 ..< 50 {
		if sync.atomic_load(&ms.got_typing) {
			break
		}
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, sync.atomic_load(&ms.got_typing), "server should receive client typing frame")
}

@(private)
Mock_Attachment_HTTP_Server :: struct {
	listen_sock:    net.TCP_Socket,
	bound_port:     int,
	got_upload:     bool,
	got_put:        bool,
	got_post_msg:   bool,
	got_att_ids_ok: bool,
	got_dl_auth_ok: bool,
	thr:            ^thread.Thread,
}

@(private)
mock_att_http_loop :: proc(ms: ^Mock_Attachment_HTTP_Server) {
	defer free_all(context.temp_allocator)
	for _ in 0 ..< 4 {
		sock, _, err := net.accept_tcp(ms.listen_sock)
		if err != nil {
			return
		}
		buf: [4096]byte
		n, rerr := net.recv_tcp(sock, buf[:])
		if rerr != nil || n <= 0 {
			net.close(sock)
			continue
		}
		req := string(buf[:n])
		first_line := req
		if idx := strings.index(req, "\r\n"); idx >= 0 {
			first_line = req[:idx]
		}
		body := ""
		if sep := strings.index(req, "\r\n\r\n"); sep >= 0 {
			body = req[sep + 4:]
		}

		resp_status := "200 OK"
		resp_ct := "application/json"
		resp_body := "{}"

		if strings.has_prefix(first_line, "POST /v1/channels/ch_1/uploads ") {
			sync.atomic_store(&ms.got_upload, true)
			resp_status = "201 Created"
			resp_body = fmt.tprintf(
				`{{"attachment":{{"id":"att_42","workspace_id":"ws1","channel_id":"ch_1","uploader_id":"a1","object_key":"ws1/att_42.png","filename":"shot.png","mime_type":"image/png","byte_size":4,"width":16,"height":12,"download_url":"http://127.0.0.1:%d/files/att_42.png","created_at":10}},"upload_url":"http://127.0.0.1:%d/s3put/att_42","download_url":"http://127.0.0.1:%d/files/att_42.png"}}`,
				ms.bound_port,
				ms.bound_port,
				ms.bound_port,
			)
		} else if strings.has_prefix(first_line, "PUT /s3put/att_42 ") {
			if body == "PNG!" {
				sync.atomic_store(&ms.got_put, true)
			}
			resp_ct = "text/plain"
			resp_body = "ok"
		} else if strings.has_prefix(first_line, "POST /v1/channels/ch_1/messages ") {
			sync.atomic_store(&ms.got_post_msg, true)
			Parsed :: struct {
				body:           string   `json:"body"`,
				attachment_ids: []string `json:"attachment_ids"`,
			}
			p: Parsed
			if json.unmarshal(transmute([]byte)body, &p, allocator = context.temp_allocator) == nil {
				if p.body == "" && len(p.attachment_ids) == 1 && p.attachment_ids[0] == "att_42" {
					sync.atomic_store(&ms.got_att_ids_ok, true)
				}
			}
			resp_status = "201 Created"
			resp_body = fmt.tprintf(
				`{{"id":"m_att","seq":11,"workspace_id":"ws1","channel_id":"ch_1","author_id":"a1","body":"","attachments":[{{"id":"att_42","workspace_id":"ws1","channel_id":"ch_1","message_id":"m_att","uploader_id":"a1","object_key":"ws1/att_42.png","filename":"shot.png","mime_type":"image/png","byte_size":4,"width":16,"height":12,"download_url":"http://127.0.0.1:%d/files/att_42.png","created_at":10}}],"created_at":11}}`,
				ms.bound_port,
			)
		} else if strings.has_prefix(first_line, "GET /files/att_42.png ") {
			low := strings.to_lower(req, context.temp_allocator)
			if strings.contains(low, "authorization: bearer tok_att_test") && strings.contains(low, "x-awen-workspace: ws1") {
				sync.atomic_store(&ms.got_dl_auth_ok, true)
			}
			resp_ct = "image/png"
			resp_body = "PNG!"
		}

		wire := fmt.tprintf(
			"HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
			resp_status,
			resp_ct,
			len(resp_body),
			resp_body,
		)
		_ = protocol.send_all(sock, transmute([]byte)wire)
		net.close(sock)
	}
}

@(test)
test_api_upload_and_post_message_with_attachments :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ms := new(Mock_Attachment_HTTP_Server)
	defer free(ms)
	lsock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ms.listen_sock = lsock
	bep, _ := net.bound_endpoint(lsock)
	ms.bound_port = bep.port
	ms.thr = thread.create_and_start_with_poly_data(ms, mock_att_http_loop)
	defer {
		_ = net.shutdown(ms.listen_sock, .Both)
		net.close(ms.listen_sock)
		thread.join(ms.thr)
		thread.destroy(ms.thr)
	}

	api := api_client_init(fmt.tprintf("http://127.0.0.1:%d", ms.bound_port), "tok_att_test", "ws1")
	defer api_client_destroy(&api)

	raw := transmute([]byte)string("PNG!")
	up, uerr := api_upload_bytes(&api, "ch_1", "shot.png", "image/png", raw, width = 16, height = 12, allocator = context.temp_allocator)
	testing.expect_value(t, uerr, "")
	testing.expect_value(t, up.attachment.id, "att_42")
	testing.expect(t, sync.atomic_load(&ms.got_upload))
	testing.expect(t, sync.atomic_load(&ms.got_put))

	msg, merr := api_post_message(&api, "ch_1", "", attachment_ids = {up.attachment.id}, allocator = context.temp_allocator)
	testing.expect_value(t, merr, "")
	testing.expect_value(t, msg.id, "m_att")
	testing.expect_value(t, len(msg.attachments), 1)
	testing.expect_value(t, msg.attachments[0].filename, "shot.png")
	testing.expect(t, sync.atomic_load(&ms.got_post_msg))
	testing.expect(t, sync.atomic_load(&ms.got_att_ids_ok))

	dl, derr := api_download_bytes(&api, msg.attachments[0].download_url, allocator = context.temp_allocator)
	testing.expect_value(t, derr, "")
	testing.expect_value(t, string(dl), "PNG!")
	testing.expect(t, sync.atomic_load(&ms.got_dl_auth_ok))
}

Mock_Admin_HTTP_Server :: struct {
	listen_sock:  net.TCP_Socket,
	bound_port:   int,
	thr:          ^thread.Thread,
	got_revoke:   bool,
	got_rename:   bool,
	got_session:  bool,
}

@(private = "file")
mock_admin_http_loop :: proc(ms: ^Mock_Admin_HTTP_Server) {
	for {
		sock, _, aerr := net.accept_tcp(ms.listen_sock)
		if aerr != nil {
			return
		}
		buf: [4096]u8
		n, rerr := net.recv_tcp(sock, buf[:])
		if rerr != nil || n <= 0 {
			net.close(sock)
			continue
		}
		req := string(buf[:n])
		first_line := req
		if idx := strings.index(req, "\r\n"); idx >= 0 {
			first_line = req[:idx]
		}
		body := ""
		if sep := strings.index(req, "\r\n\r\n"); sep >= 0 {
			body = req[sep + 4:]
		}

		resp_status := "200 OK"
		resp_body := "{}"
		if strings.has_prefix(first_line, "GET /api/auth/session ") {
			sync.atomic_store(&ms.got_session, true)
			resp_body = `{"signedIn":true,"authMode":"oidc","visiofficeOrgs":true,"accountsConsoleUrl":"https://accounts.visioffice.app/"}`
		} else if strings.has_prefix(first_line, "DELETE /v1/workspaces/ws1/actors/ag_9 ") {
			sync.atomic_store(&ms.got_revoke, true)
			resp_body = `{"revoked_actor_ids":["ag_9"]}`
		} else if strings.has_prefix(first_line, "PATCH /v1/workspaces/ws1 ") {
			Parsed :: struct {
				name: string `json:"name"`,
			}
			p: Parsed
			if json.unmarshal(transmute([]byte)body, &p, allocator = context.temp_allocator) == nil && p.name == "RegAtlas HQ" {
				sync.atomic_store(&ms.got_rename, true)
				resp_body = `{"id":"ws1","slug":"regatlas","name":"RegAtlas HQ","role":"owner","created_at":10}`
			} else {
				resp_status = "400 Bad Request"
				resp_body = `{"error":"invalid name"}`
			}
		}

		wire := fmt.tprintf(
			"HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
			resp_status,
			len(resp_body),
			resp_body,
		)
		_ = protocol.send_all(sock, transmute([]byte)wire)
		net.close(sock)
	}
}

@(test)
test_admin_rest_helpers_and_accounts_console_url :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// resolve_accounts_console_url cases
	testing.expect_value(
		t,
		resolve_accounts_console_url("https://chat.visioffice.app", {accounts_console_url = "https://accounts.example.org/"}),
		"https://accounts.example.org",
	)
	testing.expect_value(
		t,
		resolve_accounts_console_url("https://chat.visioffice.app", {}),
		"https://accounts.visioffice.app",
	)
	testing.expect_value(
		t,
		resolve_accounts_console_url("http://127.0.0.1:8080", {visioffice_orgs = true}),
		"https://accounts.visioffice.app",
	)
	testing.expect_value(
		t,
		resolve_accounts_console_url("http://127.0.0.1:8080", {}, external_org_id = "org_123"),
		"https://accounts.visioffice.app",
	)
	testing.expect_value(
		t,
		resolve_accounts_console_url("http://127.0.0.1:8080", {}),
		"",
	)

	ms := new(Mock_Admin_HTTP_Server)
	defer free(ms)
	lsock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ms.listen_sock = lsock
	bep, _ := net.bound_endpoint(lsock)
	ms.bound_port = bep.port
	ms.thr = thread.create_and_start_with_poly_data(ms, mock_admin_http_loop)
	defer {
		_ = net.shutdown(ms.listen_sock, .Both)
		net.close(ms.listen_sock)
		thread.join(ms.thr)
		thread.destroy(ms.thr)
	}

	api := api_client_init(fmt.tprintf("http://127.0.0.1:%d", ms.bound_port), "tok_admin_test", "ws1")
	defer api_client_destroy(&api)

	sess, serr := api_auth_session(&api, allocator = context.temp_allocator)
	testing.expect_value(t, serr, "")
	testing.expect(t, sess.visioffice_orgs)
	testing.expect_value(t, resolve_accounts_console_url(api.base_url, sess), "https://accounts.visioffice.app")
	testing.expect(t, sync.atomic_load(&ms.got_session))

	revoked, rerr := api_revoke_actor(&api, "ws1", "ag_9", allocator = context.temp_allocator)
	testing.expect_value(t, rerr, "")
	testing.expect_value(t, len(revoked), 1)
	testing.expect_value(t, revoked[0], "ag_9")
	testing.expect(t, sync.atomic_load(&ms.got_revoke))

	ws, werr := api_rename_workspace(&api, "ws1", "RegAtlas HQ", allocator = context.temp_allocator)
	testing.expect_value(t, werr, "")
	testing.expect_value(t, ws.name, "RegAtlas HQ")
	testing.expect(t, sync.atomic_load(&ms.got_rename))
}

// #36 Admin Tabs & Custom Emoji
@(private = "file")
Mock_Admin_Ext_HTTP :: struct {
	listen_sock: net.TCP_Socket,
	bound_port:  int,
	thr:         ^thread.Thread,
	got_arch:    bool,
	got_unarch:  bool,
	got_audit:   bool,
	got_emj_add: bool,
	got_emj_del: bool,
}

@(private = "file")
mock_admin_ext_http_loop :: proc(ms: ^Mock_Admin_Ext_HTTP) {
	for {
		sock, _, err := net.accept_tcp(ms.listen_sock)
		if err != nil {
			break
		}
		buf: [4096]byte
		n, rerr := net.recv_tcp(sock, buf[:])
		if rerr == nil && n > 0 {
			req := string(buf[:n])
			status := "200 OK"
			body := `{}`
			if strings.has_prefix(req, "GET /v1/workspaces/ws1/channels?include_archived=true") {
				sync.atomic_store(&ms.got_arch, true)
				body = `{"channels":[{"id":"ch1","workspace_id":"ws1","kind":"public","name":"general","archived_at":0},{"id":"ch2","workspace_id":"ws1","kind":"public","name":"old-a","archived_at":1000},{"id":"ch3","workspace_id":"ws1","kind":"private","name":"old-b","archived_at":2000}]}`
			} else if strings.has_prefix(req, "PATCH /v1/channels/ch2") {
				sync.atomic_store(&ms.got_unarch, true)
				body = `{"id":"ch2","workspace_id":"ws1","kind":"public","name":"old-a","archived_at":0}`
			} else if strings.has_prefix(req, "GET /v1/workspaces/ws1/audit-logs?limit=50") {
				sync.atomic_store(&ms.got_audit, true)
				body = `{"audit_logs":[{"id":"aud1","workspace_id":"ws1","actor_id":"u1","action":"channel.archived","target_id":"ch2","detail":"Archived #old-a","created_at":1700000000}]}`
			} else if strings.has_prefix(req, "POST /v1/workspaces/ws1/emoji") {
				sync.atomic_store(&ms.got_emj_add, true)
				status = "201 Created"
				body = `{"emoji":{"id":"emj1","workspace_id":"ws1","shortcode":"ship_it","image_url":"data:image/png;base64,AA==","created_by":"u1","created_at":1700000000}}`
			} else if strings.has_prefix(req, "DELETE /v1/workspaces/ws1/emoji/ship_it") {
				sync.atomic_store(&ms.got_emj_del, true)
				body = `{"ok":true,"id":"emj1","workspace_id":"ws1","shortcode":"ship_it"}`
			}
			resp := fmt.tprintf("HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", status, len(body), body)
			_ = protocol.send_all(sock, transmute([]byte)resp)
		}
		net.close(sock)
		free_all(context.temp_allocator)
	}
}

@(test)
test_admin_archived_audit_and_custom_emoji_rest :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ms := new(Mock_Admin_Ext_HTTP)
	defer free(ms)
	lsock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ms.listen_sock = lsock
	bep, _ := net.bound_endpoint(lsock)
	ms.bound_port = bep.port
	ms.thr = thread.create_and_start_with_poly_data(ms, mock_admin_ext_http_loop)
	defer {
		_ = net.shutdown(ms.listen_sock, .Both)
		net.close(ms.listen_sock)
		thread.join(ms.thr)
		thread.destroy(ms.thr)
	}

	api := api_client_init(fmt.tprintf("http://127.0.0.1:%d", ms.bound_port), "tok_ext_test", "ws1")
	defer api_client_destroy(&api)

	arch, aerr := api_list_archived_channels(&api, "ws1", allocator = context.temp_allocator)
	testing.expect_value(t, aerr, "")
	testing.expect_value(t, len(arch), 2)
	testing.expect_value(t, arch[0].id, "ch3") // newest archived first
	testing.expect_value(t, arch[1].id, "ch2")
	testing.expect(t, sync.atomic_load(&ms.got_arch))

	restored, uerr := api_unarchive_channel(&api, "ch2", allocator = context.temp_allocator)
	testing.expect_value(t, uerr, "")
	testing.expect_value(t, restored.id, "ch2")
	testing.expect_value(t, restored.archived_at, i64(0))
	testing.expect(t, sync.atomic_load(&ms.got_unarch))

	logs, llog_err := api_list_audit_logs(&api, "ws1", limit = 50, allocator = context.temp_allocator)
	testing.expect_value(t, llog_err, "")
	testing.expect_value(t, len(logs), 1)
	testing.expect_value(t, logs[0].action, "channel.archived")
	testing.expect(t, sync.atomic_load(&ms.got_audit))

	created, cerr := api_create_custom_emoji_data_url(&api, "ws1", "ship_it", "data:image/png;base64,AA==", allocator = context.temp_allocator)
	testing.expect_value(t, cerr, "")
	testing.expect_value(t, created.emoji.shortcode, "ship_it")
	testing.expect(t, sync.atomic_load(&ms.got_emj_add))

	derr := api_delete_custom_emoji(&api, "ws1", "ship_it")
	testing.expect_value(t, derr, "")
	testing.expect(t, sync.atomic_load(&ms.got_emj_del))

	// WS channel.updated with archived_at == 0 restores an unarchived channel back into Client_State.
	st: Client_State
	state_init(&st)
	defer state_destroy(&st)
	state_apply_ws_frame(&st, `{"op":"event","event":{"type":"channel.updated","payload_json":"{\"id\":\"ch2\",\"workspace_id\":\"ws1\",\"kind\":\"public\",\"name\":\"old-a\",\"archived_at\":0}"}}`)
	testing.expect_value(t, len(st.channels), 1)
	testing.expect_value(t, st.channels[0].id, "ch2")
}

// #32 Channel Details
Mock_Ch_Det_HTTP_Server :: struct {
	listen_sock:  net.TCP_Socket,
	bound_port:   int,
	thr:          ^thread.Thread,
	got_list:     bool,
	got_add:      bool,
	got_remove:   bool,
	got_notif:    bool,
	got_unarchive: bool,
}

@(private = "file")
mock_ch_det_http_loop :: proc(ms: ^Mock_Ch_Det_HTTP_Server) {
	for {
		sock, _, aerr := net.accept_tcp(ms.listen_sock)
		if aerr != nil {
			return
		}
		defer free_all(context.temp_allocator)

		buf: [4096]byte
		n, rerr := net.recv_tcp(sock, buf[:])
		if rerr != nil || n <= 0 {
			net.close(sock)
			continue
		}
		req_str := string(buf[:n])
		first_line := req_str
		if idx := strings.index(req_str, "\r\n"); idx >= 0 {
			first_line = req_str[:idx]
		}
		body := ""
		if sep := strings.index(req_str, "\r\n\r\n"); sep >= 0 {
			body = req_str[sep + 4:]
		}

		resp_status := "200 OK"
		resp_body := "{}"
		if strings.has_prefix(first_line, "GET /v1/channels/ch_priv/members ") {
			sync.atomic_store(&ms.got_list, true)
			resp_body = `{"members":[{"actor":{"id":"u1","workspace_id":"ws1","kind":"human","handle":"alice","display_name":"Alice","status":"active","created_at":1},"role":"owner","joined_at":10},{"actor":{"id":"ag1","workspace_id":"ws1","kind":"agent","handle":"codex","display_name":"Codex","status":"active","created_at":2},"role":"member","joined_at":20}]}`
		} else if strings.has_prefix(first_line, "POST /v1/channels/ch_priv/members ") {
			Parsed :: struct {
				actor_id: string `json:"actor_id"`,
				role:     string `json:"role"`,
			}
			p: Parsed
			if json.unmarshal(transmute([]byte)body, &p, allocator = context.temp_allocator) == nil && p.actor_id == "u2" && p.role == "member" {
				sync.atomic_store(&ms.got_add, true)
				resp_body = `{"type":"member.joined"}`
			} else {
				resp_status = "400 Bad Request"
				resp_body = `{"error":"bad actor_id"}`
			}
		} else if strings.has_prefix(first_line, "DELETE /v1/channels/ch_priv/members/ag1 ") {
			sync.atomic_store(&ms.got_remove, true)
			resp_body = `{"type":"channel.member_removed"}`
		} else if strings.has_prefix(first_line, "PUT /v1/channels/ch_priv/notifications ") {
			if strings.contains(body, `"mentions"`) {
				sync.atomic_store(&ms.got_notif, true)
				resp_body = `{"channel_id":"ch_priv","level":"mentions","updated_at":99}`
			} else {
				resp_status = "400 Bad Request"
				resp_body = `{"error":"bad level"}`
			}
		} else if strings.has_prefix(first_line, "PATCH /v1/channels/ch_priv ") {
			if strings.contains(body, `"archived":false`) {
				sync.atomic_store(&ms.got_unarchive, true)
				resp_body = `{"id":"ch_priv","workspace_id":"ws1","kind":"private","name":"ops","topic":"Runbooks","archived_at":0}`
			}
		}

		wire := fmt.tprintf(
			"HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
			resp_status,
			len(resp_body),
			resp_body,
		)
		_ = protocol.send_all(sock, transmute([]byte)wire)
		net.close(sock)
	}
}

@(test)
test_channel_details_members_and_notifications_rest :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ms := new(Mock_Ch_Det_HTTP_Server)
	defer free(ms)
	lsock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ms.listen_sock = lsock
	bep, _ := net.bound_endpoint(lsock)
	ms.bound_port = bep.port
	ms.thr = thread.create_and_start_with_poly_data(ms, mock_ch_det_http_loop)
	defer {
		_ = net.shutdown(ms.listen_sock, .Both)
		net.close(ms.listen_sock)
		thread.join(ms.thr)
		thread.destroy(ms.thr)
	}

	api := api_client_init(fmt.tprintf("http://127.0.0.1:%d", ms.bound_port), "tok_ch_det", "ws1")
	defer api_client_destroy(&api)

	members, merr := api_list_channel_members(&api, "ch_priv", allocator = context.temp_allocator)
	testing.expect_value(t, merr, "")
	testing.expect_value(t, len(members), 2)
	testing.expect_value(t, members[0].actor.handle, "alice")
	testing.expect_value(t, members[0].role, "owner")
	testing.expect_value(t, members[1].actor.kind, "agent")
	testing.expect(t, sync.atomic_load(&ms.got_list))

	aerr := api_add_channel_member(&api, "ch_priv", "u2")
	testing.expect_value(t, aerr, "")
	testing.expect(t, sync.atomic_load(&ms.got_add))

	rerr := api_remove_channel_member(&api, "ch_priv", "ag1")
	testing.expect_value(t, rerr, "")
	testing.expect(t, sync.atomic_load(&ms.got_remove))

	nerr := api_set_channel_notification_level(&api, "ch_priv", "mentions")
	testing.expect_value(t, nerr, "")
	testing.expect(t, sync.atomic_load(&ms.got_notif))

	ch, uerr := api_update_channel(&api, "ch_priv", archived = false, allocator = context.temp_allocator)
	testing.expect_value(t, uerr, "")
	testing.expect_value(t, ch.archived_at, i64(0))
	testing.expect(t, sync.atomic_load(&ms.got_unarchive))
}

// #33 Status & Reminders
Mock_Reminders_HTTP_Server :: struct {
	listen_sock: net.TCP_Socket,
	bound_port:  int,
	thr:         ^thread.Thread,
	got_create:  bool,
	got_list:    bool,
	got_delete:  bool,
	got_status:  bool,
	got_dnd:     bool,
}

@(private = "file")
mock_reminders_http_loop :: proc(ms: ^Mock_Reminders_HTTP_Server) {
	for {
		sock, _, aerr := net.accept_tcp(ms.listen_sock)
		if aerr != nil {
			return
		}
		buf: [4096]u8
		total := 0
		for total < len(buf) {
			n, rerr := net.recv_tcp(sock, buf[total:])
			if rerr != nil || n <= 0 {
				break
			}
			total += n
			req_so_far := string(buf[:total])
			if sep := strings.index(req_so_far, "\r\n\r\n"); sep >= 0 {
				// Check if body is already present or not expected (GET/DELETE).
				if strings.has_prefix(req_so_far, "GET ") || strings.has_prefix(req_so_far, "DELETE ") || len(req_so_far) > sep + 4 {
					break
				}
			}
		}
		if total <= 0 {
			net.close(sock)
			continue
		}
		req := string(buf[:total])
		first_line := req
		if idx := strings.index(req, "\r\n"); idx >= 0 {
			first_line = req[:idx]
		}
		body := ""
		if sep := strings.index(req, "\r\n\r\n"); sep >= 0 {
			body = req[sep + 4:]
		}

		resp_status := "200 OK"
		resp_body := "{}"
		if strings.has_prefix(first_line, "POST /v1/me/reminders ") {
			sync.atomic_store(&ms.got_create, true)
			resp_status = "201 Created"
			resp_body = `{"id":"rem_1","workspace_id":"ws1","channel_id":"ch1","actor_id":"u1","text":"Review PR","remind_at":1800000900,"created_at":1800000000}`
		} else if strings.has_prefix(first_line, "GET /v1/me/reminders ") {
			sync.atomic_store(&ms.got_list, true)
			resp_body = `{"reminders":[{"id":"rem_1","workspace_id":"ws1","channel_id":"ch1","actor_id":"u1","text":"Review PR","remind_at":1800000900,"created_at":1800000000}]}`
		} else if strings.has_prefix(first_line, "DELETE /v1/me/reminders/rem_1 ") {
			sync.atomic_store(&ms.got_delete, true)
			resp_body = `{"ok":true}`
		} else if strings.has_prefix(first_line, "PATCH /v1/me/status ") {
			sync.atomic_store(&ms.got_status, true)
			resp_body = `{"id":"u1","kind":"human","handle":"alice","display_name":"Alice","status":"active","status_text":"Deep focus","status_emoji":"🎧"}`
		} else if strings.has_prefix(first_line, "PATCH /v1/me/dnd ") {
			if strings.contains(body, `"minutes":60`) || strings.contains(body, `"dnd_until":0`) {
				sync.atomic_store(&ms.got_dnd, true)
				if strings.contains(body, `"dnd_until":0`) {
					resp_body = `{"id":"u1","kind":"human","handle":"alice","display_name":"Alice","status":"active","dnd_until":0}`
				} else {
					resp_body = `{"id":"u1","kind":"human","handle":"alice","display_name":"Alice","status":"active","dnd_until":1800003600}`
				}
			} else {
				resp_status = "400 Bad Request"
				resp_body = `{"error":"unexpected dnd payload"}`
			}
		}

		wire := fmt.tprintf(
			"HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
			resp_status,
			len(resp_body),
			resp_body,
		)
		_ = protocol.send_all(sock, transmute([]byte)wire)
		net.close(sock)
	}
}

@(test)
test_status_dnd_and_reminders_rest_helpers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ms := new(Mock_Reminders_HTTP_Server)
	defer free(ms)
	lsock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ms.listen_sock = lsock
	bep, _ := net.bound_endpoint(lsock)
	ms.bound_port = bep.port
	ms.thr = thread.create_and_start_with_poly_data(ms, mock_reminders_http_loop)
	defer {
		_ = net.shutdown(ms.listen_sock, .Both)
		net.close(ms.listen_sock)
		thread.join(ms.thr)
		thread.destroy(ms.thr)
	}

	api := api_client_init(fmt.tprintf("http://127.0.0.1:%d", ms.bound_port), "tok_rem_test", "ws1")
	defer api_client_destroy(&api)

	actor, serr := api_update_my_status(&api, "Deep focus", "🎧", allocator = context.temp_allocator)
	testing.expect_value(t, serr, "")
	testing.expect_value(t, actor.status_text, "Deep focus")
	testing.expect_value(t, actor.status_emoji, "🎧")
	testing.expect(t, sync.atomic_load(&ms.got_status))

	dnd_actor, derr := api_set_dnd(&api, minutes = 60, allocator = context.temp_allocator)
	testing.expect_value(t, derr, "")
	testing.expect_value(t, dnd_actor.dnd_until, i64(1800003600))
	testing.expect(t, sync.atomic_load(&ms.got_dnd))

	dnd_off, doff_err := api_set_dnd(&api, minutes = 0, dnd_until = 0, allocator = context.temp_allocator)
	testing.expect_value(t, doff_err, "")
	testing.expect_value(t, dnd_off.dnd_until, i64(0))

	created, cerr := api_create_reminder(&api, "ch1", "Review PR", 1800000900, allocator = context.temp_allocator)
	testing.expect_value(t, cerr, "")
	testing.expect_value(t, created.id, "rem_1")
	testing.expect_value(t, created.text, "Review PR")
	testing.expect(t, sync.atomic_load(&ms.got_create))

	list, lerr2 := api_list_reminders(&api, allocator = context.temp_allocator)
	testing.expect_value(t, lerr2, "")
	testing.expect_value(t, len(list), 1)
	testing.expect_value(t, list[0].id, "rem_1")
	testing.expect(t, sync.atomic_load(&ms.got_list))

	del_err := api_delete_reminder(&api, "rem_1")
	testing.expect_value(t, del_err, "")
	testing.expect(t, sync.atomic_load(&ms.got_delete))
}

@(test)
test_state_notification_metadata_mentions_threads_jams :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Pure mention matching check (zero leaks).
	testing.expect(t, client_body_mentions_actor_or_broadcast("Hey @ryan check this", "ryan"))
	testing.expect(t, client_body_mentions_actor_or_broadcast("Heads up @HERE!", "ryan"))
	testing.expect(t, client_body_mentions_actor_or_broadcast("Alert @channel", "ryan"))
	testing.expect(t, !client_body_mentions_actor_or_broadcast("Email test@ryan.dev", "ryan"))
	testing.expect(t, !client_body_mentions_actor_or_broadcast("Hello @ryansmith", "ryan"))

	st: Client_State
	state_init(&st)
	defer state_destroy(&st)

	st.me = protocol.Actor{id = "a_me", handle = "ryan", display_name = "Ryan"}
	st.has_me = true
	append(&st.actors, st.me)
	append(&st.actors, protocol.Actor{id = "a_alice", handle = "alice", display_name = "Alice"})
	append(&st.channels, protocol.Channel{id = "ch_gen", workspace_id = "ws1", kind = "public", name = "general"})
	append(&st.channels, protocol.Channel{id = "ch_dm", workspace_id = "ws1", kind = "dm", name = "Alice"})

	// 1. User posts root message, then Alice replies in thread -> notification_is_thread_reply == true.
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":1,"id":"e1","workspace_id":"ws1","channel_id":"ch_gen","actor_id":"a_me","type":"message.created","payload_json":"{\"id\":\"m_root\",\"seq\":1,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_gen\",\"author_id\":\"a_me\",\"body\":\"Starting thread\"}","created_at":1}}`)
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":2,"id":"e2","workspace_id":"ws1","channel_id":"ch_gen","actor_id":"a_alice","type":"message.created","payload_json":"{\"id\":\"m_rep\",\"seq\":2,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_gen\",\"thread_root_id\":\"m_root\",\"author_id\":\"a_alice\",\"body\":\"Great idea!\"}","created_at":2}}`)
	testing.expect_value(t, st.notification_kind, Client_Notification_Kind.Thread_Reply)
	testing.expect(t, st.notification_is_thread_reply)
	testing.expect(t, !st.notification_is_dm)
	testing.expect(t, !st.notification_is_mention)
	testing.expect(t, !st.notification_is_jam)

	// 2. DM message from Alice -> notification_is_dm == true.
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":3,"id":"e3","workspace_id":"ws1","channel_id":"ch_dm","actor_id":"a_alice","type":"message.created","payload_json":"{\"id\":\"m_dm\",\"seq\":3,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_dm\",\"author_id\":\"a_alice\",\"body\":\"Hi @ryan\"}","created_at":3}}`)
	testing.expect_value(t, st.notification_kind, Client_Notification_Kind.Message)
	testing.expect(t, st.notification_is_dm)
	testing.expect(t, st.notification_is_mention)

	// 3. jam.started from Alice -> notification_is_jam == true.
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":4,"id":"e4","workspace_id":"ws1","channel_id":"ch_gen","actor_id":"a_alice","type":"jam.started","payload_json":"{\"id\":\"j1\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch_gen\",\"title\":\"Morning Standup\",\"status\":\"active\",\"started_by\":\"a_alice\"}","created_at":4}}`)
	testing.expect_value(t, st.notification_kind, Client_Notification_Kind.Jam_Started)
	testing.expect(t, st.notification_is_jam)
	testing.expect_value(t, st.notification_body, "Morning Standup")
	testing.expect_value(t, st.notification_title, "Alice")
}

// A 401 from the server is remembered once so the app can show its signed-out screen;
// other failures are not.
@(test)
test_unauthorized_is_recorded_once :: proc(t: ^testing.T) {
	_ = take_unauthorized()
	_ = api_error_message(httpclient.Response{status = 500, body = `{"error":"boom"}`}, context.temp_allocator)
	testing.expect(t, !take_unauthorized(), "a 500 is not a sign-out")
	msg := api_error_message(httpclient.Response{status = 401, body = `{"error":"session ended"}`}, context.temp_allocator)
	testing.expect_value(t, msg, "HTTP 401: session ended")
	testing.expect(t, take_unauthorized(), "a 401 is recorded")
	testing.expect(t, !take_unauthorized(), "and reported only once")
	free_all(context.temp_allocator)
}

@(test)
test_jam_transcript_ws_ingestion_and_dedup :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	st: Client_State
	state_init(&st)
	defer state_destroy(&st)

	// Load initial persisted transcript
	state_set_jam_transcripts(&st, "jam_1", []protocol.Jam_Transcript{
		{id = "tr_1", jam_id = "jam_1", channel_id = "ch_gen", speaker_label = "Alice", text = "Kickoff started", is_final = true, created_at = 100},
	})
	got := state_list_jam_transcripts(&st, "jam_1", context.temp_allocator)
	testing.expect_value(t, len(got), 1)
	testing.expect_value(t, got[0].text, "Kickoff started")

	// Live jam.transcript WS event appends a new segment
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":10,"id":"ev10","workspace_id":"ws1","channel_id":"ch_gen","actor_id":"a_bob","type":"jam.transcript","payload_json":"{\"id\":\"tr_2\",\"jam_id\":\"jam_1\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch_gen\",\"speaker_actor_id\":\"a_bob\",\"speaker_label\":\"Bob\",\"text\":\"Let us ship 37 today\",\"is_final\":true,\"created_at\":110}","created_at":110}}`)
	got = state_list_jam_transcripts(&st, "jam_1", context.temp_allocator)
	testing.expect_value(t, len(got), 2)
	testing.expect_value(t, got[1].speaker_label, "Bob")
	testing.expect_value(t, got[1].text, "Let us ship 37 today")

	// Duplicate ID updates in place without duplicating rows
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":11,"id":"ev11","workspace_id":"ws1","channel_id":"ch_gen","actor_id":"a_bob","type":"jam.transcript","payload_json":"{\"id\":\"tr_2\",\"jam_id\":\"jam_1\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch_gen\",\"speaker_actor_id\":\"a_bob\",\"speaker_label\":\"Bob\",\"text\":\"Let us ship #37 today!\",\"is_final\":true,\"created_at\":110}","created_at":110}}`)
	got = state_list_jam_transcripts(&st, "jam_1", context.temp_allocator)
	testing.expect_value(t, len(got), 2)
	testing.expect_value(t, got[1].text, "Let us ship #37 today!")
}

@(test)
test_state_learns_new_and_unknown_actors :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	st: Client_State
	state_init(&st)
	defer state_destroy(&st)
	append(&st.channels, protocol.Channel{id = "ch_gen", kind = "public", name = "general"})

	// Someone unknown posts: ask for a fresh list, and never show their raw ID.
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":1,"id":"e1","workspace_id":"ws1","channel_id":"ch_gen","actor_id":"act_new","type":"message.created","payload_json":"{\"id\":\"m1\",\"seq\":1,\"channel_id\":\"ch_gen\",\"author_id\":\"act_new\",\"body\":\"hi\"}","created_at":1}}`)
	testing.expect(t, st.pending_actors_refresh)
	testing.expect_value(t, st.notification_title, UNKNOWN_ACTOR_NAME)

	// Someone unknown comes online.
	st.pending_actors_refresh = false
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"presence.updated","actor_id":"act_new","online":true,"payload":{"actor_id":"act_new","online":true},"ts":2}`)
	testing.expect(t, st.pending_actors_refresh)

	// actor.updated adds them, then renames them without a second entry.
	st.pending_actors_refresh = false
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":2,"id":"e2","workspace_id":"ws1","channel_id":"","actor_id":"act_new","type":"actor.updated","payload_json":"{\"id\":\"act_new\",\"workspace_id\":\"ws1\",\"kind\":\"human\",\"handle\":\"alex\",\"display_name\":\"Alex\",\"status\":\"active\"}","created_at":2}}`)
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":3,"id":"e3","workspace_id":"ws1","channel_id":"","actor_id":"act_new","type":"actor.updated","payload_json":"{\"id\":\"act_new\",\"workspace_id\":\"ws1\",\"kind\":\"human\",\"handle\":\"alex\",\"display_name\":\"Alex P\",\"status\":\"active\"}","created_at":3}}`)
	testing.expect_value(t, len(st.actors), 1)
	testing.expect_value(t, st.actors[0].display_name, "Alex P")

	// Now known: their messages use the name and need no refresh.
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":4,"id":"e4","workspace_id":"ws1","channel_id":"ch_gen","actor_id":"act_new","type":"message.created","payload_json":"{\"id\":\"m2\",\"seq\":4,\"channel_id\":\"ch_gen\",\"author_id\":\"act_new\",\"body\":\"hello\"}","created_at":4}}`)
	testing.expect(t, !st.pending_actors_refresh)
	testing.expect_value(t, st.notification_title, "Alex P")
}

@(test)
test_presence_away_frames :: proc(t: ^testing.T) {
	st: Client_State
	state_init(&st)
	defer state_destroy(&st)

	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"presence.updated","actor_id":"a2","online":true,"away":false,"payload":{"actor_id":"a2","online":true,"away":false},"ts":1}`)
	testing.expect(t, st.online_actor_ids["a2"])
	testing.expect(t, !actor_is_away_locked(&st, "a2"))

	// Every window of theirs went idle.
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"presence.updated","actor_id":"a2","online":true,"away":true,"payload":{"actor_id":"a2","online":true,"away":true},"ts":2}`)
	testing.expect(t, actor_is_away_locked(&st, "a2"))

	// Back at the keyboard.
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"presence.updated","actor_id":"a2","online":true,"away":false,"payload":{"actor_id":"a2","online":true,"away":false},"ts":3}`)
	testing.expect(t, !actor_is_away_locked(&st, "a2"))

	// Going offline clears away, and an older server that never sends "away" means active.
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"presence.updated","actor_id":"a2","online":true,"away":true,"payload":{"actor_id":"a2","online":true,"away":true},"ts":4}`)
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"presence.updated","actor_id":"a2","online":false,"payload":{"actor_id":"a2","online":false},"ts":5}`)
	testing.expect(t, !st.online_actor_ids["a2"])
	testing.expect_value(t, len(st.away_actor_ids), 0)
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"presence.updated","actor_id":"a2","online":true,"payload":{"actor_id":"a2","online":true},"ts":6}`)
	testing.expect(t, !actor_is_away_locked(&st, "a2"))
}

@(test)
test_actor_updated_carries_profile_picture :: proc(t: ^testing.T) {
	st: Client_State
	state_init(&st)
	defer state_destroy(&st)
	st.has_me = true
	st.me = protocol.Actor{id = "act_me", workspace_id = "ws1", kind = "human", handle = "me", display_name = "Me"}
	append(&st.actors, st.me)

	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":2,"id":"e2","workspace_id":"ws1","channel_id":"","actor_id":"act_me","type":"actor.updated","payload_json":"{\"id\":\"act_me\",\"workspace_id\":\"ws1\",\"kind\":\"human\",\"handle\":\"me\",\"display_name\":\"Me\",\"avatar_url\":\"/v1/workspaces/ws1/avatars/act_me/avt_1\",\"status\":\"active\"}","created_at":2}}`)
	testing.expect_value(t, len(st.actors), 1)
	testing.expect_value(t, st.actors[0].avatar_url, "/v1/workspaces/ws1/avatars/act_me/avt_1")
	testing.expect_value(t, st.me.avatar_url, "/v1/workspaces/ws1/avatars/act_me/avt_1")

	// Removing the picture clears it for me too.
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":3,"id":"e3","workspace_id":"ws1","channel_id":"","actor_id":"act_me","type":"actor.updated","payload_json":"{\"id\":\"act_me\",\"workspace_id\":\"ws1\",\"kind\":\"human\",\"handle\":\"me\",\"display_name\":\"Me\",\"avatar_url\":\"\",\"status\":\"active\"}","created_at":3}}`)
	testing.expect_value(t, st.me.avatar_url, "")
	testing.expect_value(t, st.actors[0].avatar_url, "")
}

@(test)
test_state_thread_scoped_typing_and_labels :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	st: Client_State
	state_init(&st)
	defer state_destroy(&st)

	st.me = protocol.Actor{id = "a_me", handle = "ryan", display_name = "Ryan"}
	st.has_me = true

	now := protocol.now_unix()

	// Thread-scoped typing with agent label must NOT pollute channel-level typing.
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"typing","channel_id":"ch_1","thread_root_id":"msg_root","actor_id":"agt_comms","label":"Visitor","ts":101}`)
	ch_typers := state_active_channel_typers(&st, "ch_1", now)
	testing.expect_value(t, len(ch_typers), 0)

	th_typers := state_active_thread_typers(&st, "msg_root", now)
	testing.expect_value(t, len(th_typers), 1)
	testing.expect_value(t, th_typers[0].actor_id, "agt_comms")
	testing.expect_value(t, th_typers[0].label, "Visitor")

	// Channel-level typing stays isolated from thread-scoped typing.
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"typing","channel_id":"ch_1","actor_id":"a_alice","ts":102}`)
	ch_typers = state_active_channel_typers(&st, "ch_1", now)
	testing.expect_value(t, len(ch_typers), 1)
	testing.expect_value(t, ch_typers[0].actor_id, "a_alice")
	testing.expect_value(t, ch_typers[0].label, "")

	th_typers = state_active_thread_typers(&st, "msg_root", now)
	testing.expect_value(t, len(th_typers), 1)
	testing.expect_value(t, th_typers[0].actor_id, "agt_comms")

	// Updating label for same actor in same thread replaces label without duplicating entry.
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"typing","channel_id":"ch_1","thread_root_id":"msg_root","actor_id":"agt_comms","label":"Customer Jane","ts":103}`)
	th_typers = state_active_thread_typers(&st, "msg_root", now)
	testing.expect_value(t, len(th_typers), 1)
	testing.expect_value(t, th_typers[0].label, "Customer Jane")

	// Posting a thread reply clears only that thread's typing entry, keeping channel typing intact.
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":10,"id":"ev10","workspace_id":"ws1","channel_id":"ch_1","actor_id":"agt_comms","type":"message.created","payload_json":"{\"id\":\"m_rep\",\"seq\":10,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_1\",\"thread_root_id\":\"msg_root\",\"author_id\":\"agt_comms\",\"body\":\"Hello from visitor\"}","created_at":104}}`)
	th_typers = state_active_thread_typers(&st, "msg_root", now)
	testing.expect_value(t, len(th_typers), 0)
	ch_typers = state_active_channel_typers(&st, "ch_1", now)
	testing.expect_value(t, len(ch_typers), 1)

	// Expiry prunes thread typing entries too.
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"typing","channel_id":"ch_1","thread_root_id":"msg_root_2","actor_id":"a_bob","ts":105}`)
	testing.expect(t, !state_prune_expired_typers(&st, now))
	testing.expect(t, state_prune_expired_typers(&st, now + TYPING_TTL_SECONDS + 2))
	testing.expect_value(t, len(state_active_thread_typers(&st, "msg_root_2", now + TYPING_TTL_SECONDS + 2)), 0)
}

@(test)
test_external_thread_and_internal_note_ws_state :: proc(t: ^testing.T) {
	st: Client_State
	state_init(&st)
	defer state_destroy(&st)
	st.has_me = true
	st.me = protocol.Actor{id = "a_me", workspace_id = "ws1", kind = "human", handle = "me", display_name = "Me"}
	st.active_channel_id = "ch_ext"

	// 1. External thread root created via WS
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":1,"id":"e1","workspace_id":"ws1","channel_id":"ch_ext","actor_id":"a_bridge","type":"message.created","payload_json":"{\"id\":\"m_ext\",\"seq\":1,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_ext\",\"author_id\":\"a_bridge\",\"body\":\"Visitor ping\",\"external_thread\":{\"app\":\"chat\",\"channel\":\"web\",\"label\":\"Chat visitor\",\"state\":\"waiting\",\"url\":\"https://chat.example/1\"}}","created_at":10}}`)
	msgs := st.messages_by_channel["ch_ext"]
	testing.expect_value(t, len(msgs), 1)
	ext1, has_ext1 := msgs[0].external_thread.?
	testing.expect(t, has_ext1)
	testing.expect_value(t, ext1.state, "waiting")
	testing.expect_value(t, ext1.label, "Chat visitor")

	// 2. External thread state updated via message.updated
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":2,"id":"e2","workspace_id":"ws1","channel_id":"ch_ext","actor_id":"a_bridge","type":"message.updated","payload_json":"{\"id\":\"m_ext\",\"seq\":1,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_ext\",\"author_id\":\"a_bridge\",\"body\":\"Visitor ping\",\"external_thread\":{\"app\":\"chat\",\"channel\":\"web\",\"label\":\"Chat visitor\",\"state\":\"resolved\",\"url\":\"https://chat.example/1\"}}","created_at":11}}`)
	msgs2 := st.messages_by_channel["ch_ext"]
	ext2, has_ext2 := msgs2[0].external_thread.?
	testing.expect(t, has_ext2)
	testing.expect_value(t, ext2.state, "resolved")

	// 3. Internal note reply arrives in thread
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":3,"id":"e3","workspace_id":"ws1","channel_id":"ch_ext","actor_id":"a_me","type":"message.created","payload_json":"{\"id\":\"m_note\",\"seq\":3,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_ext\",\"thread_root_id\":\"m_ext\",\"author_id\":\"a_me\",\"body\":\"Private check\",\"internal\":true}","created_at":12}}`)
	tmsgs := st.thread_messages_by_root["m_ext"]
	testing.expect_value(t, len(tmsgs), 1)
	testing.expect_value(t, tmsgs[0].internal, true)
	testing.expect_value(t, len(st.messages_by_channel["ch_ext"]), 1)
}
