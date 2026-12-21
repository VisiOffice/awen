#+test
package main

import "core:testing"

import "awen:client"
import "awen:protocol"

@(test)
test_dm_peer_id_from_key :: proc(t: ^testing.T) {
	testing.expect_value(t, dm_peer_id("dm:act_a,act_b", "act_a"), "act_b")
	testing.expect_value(t, dm_peer_id("dm:act_a,act_b", "act_b"), "act_a")
	testing.expect_value(t, dm_peer_id("dm:act_a,act_b,act_c", "act_a"), "") // group DM
	testing.expect_value(t, dm_peer_id("dm:act_a,act_b", "act_z"), "")       // not mine
	testing.expect_value(t, dm_peer_id("", "act_a"), "")
}

@(test)
test_sidebar_teammates_skip_existing_dms_and_sort_online_first :: proc(t: ^testing.T) {
	actors := []protocol.Actor{
		{id = "me", kind = "human", status = "active", display_name = "Robert"},
		{id = "fr", kind = "human", status = "active", display_name = "Freddy"},
		{id = "an", kind = "human", status = "active", display_name = "antonio"},
		{id = "ch", kind = "human", status = "active", display_name = "Christopher"},
		{id = "gone", kind = "human", status = "revoked", display_name = "Left"},
		{id = "bot", kind = "agent", status = "active", display_name = "Helper"},
	}
	channels := []protocol.Channel{
		{id = "c1", kind = "public", name = "general"},
		{id = "c2", kind = "dm", name = "Freddy", dm_key = "dm:fr,me"},
	}
	online := make(map[string]bool)
	defer delete(online)
	online["ch"] = true
	online["me"] = true

	got := collect_sidebar_teammates(actors, channels, "me", online)
	testing.expect_value(t, len(got), 2)
	if len(got) == 2 {
		testing.expect_value(t, got[0].id, "ch") // online first
		testing.expect_value(t, got[1].id, "an")
	}
}

@(test)
test_idle_reports_away_and_activity_brings_back :: proc(t: ^testing.T) {
	app := new(Desktop_App)
	defer free(app)

	check_user_idle(app, false, 1_000)
	testing.expect(t, !app.ws.away)
	check_user_idle(app, false, 1_000 + AWAY_AFTER_SECONDS - 1)
	testing.expect(t, !app.ws.away)
	check_user_idle(app, false, 1_000 + AWAY_AFTER_SECONDS)
	testing.expect(t, app.ws.away)

	// The window coming to the front counts as activity.
	check_user_idle(app, true, 1_000 + AWAY_AFTER_SECONDS + 5)
	testing.expect(t, !app.ws.away)
	for s in app.ws.outgoing_queue {
		delete(s)
	}
	delete(app.ws.outgoing_queue)
}

@(test)
test_composer_highlights_known_mentions_only :: proc(t: ^testing.T) {
	app := new(Desktop_App)
	defer free(app)
	append(&app.client_state.actors, protocol.Actor{id = "an", kind = "human", status = "active", handle = "antonio"})
	defer delete(app.client_state.actors)

	text := "hi @Antonio, @nobody @here x@antonio"
	c: Builder_Cursor
	add_composer_mention_highlights(app, &c, ID_COMPOSER_FIELD, text, app.composer_mention_spans[:])
	testing.expect_value(t, c.styled_n, 1)
	spans := app.styled_texts[0].spans
	testing.expect_value(t, len(spans), 2)
	if len(spans) == 2 {
		testing.expect_value(t, text[spans[0].start:spans[0].end], "@Antonio")
		testing.expect_value(t, text[spans[1].start:spans[1].end], "@here")
	}
}

@(test)
test_channel_typers_ignore_me_and_expired :: proc(t: ^testing.T) {
	app := new(Desktop_App)
	defer free(app)
	app.client_state.has_me = true
	app.client_state.me.id = "me"
	app.client_state.typing_by_channel = make(map[string][dynamic]client.Typing_Entry)
	defer {
		for _, l in app.client_state.typing_by_channel {delete(l)}
		delete(app.client_state.typing_by_channel)
	}
	l := make([dynamic]client.Typing_Entry)
	append(&l, client.Typing_Entry{actor_id = "me", expires_at = 200})
	append(&l, client.Typing_Entry{actor_id = "fr", expires_at = 150})
	app.client_state.typing_by_channel["dm1"] = l

	testing.expect(t, channel_has_typers_locked(app, "dm1", 100))  // Freddy typing
	testing.expect(t, !channel_has_typers_locked(app, "dm1", 160)) // Freddy expired; you don't count
	testing.expect(t, !channel_has_typers_locked(app, "other", 100))
}
