package main

// Away status and the teammates listed under Direct Messages.
//
// Reserved Object_Id range (STRICT): 8_100 .. 8_199.

import "core:slice"
import "core:strings"
import "dagda:dagda"

import "awen:client"
import "awen:protocol"

// After this long without a key press, click, pointer move over the window or the
// window coming to the front, the person shows as away.
AWAY_AFTER_SECONDS :: 10 * 60

MAX_SIDEBAR_TEAMMATES      :: 20
ID_SIDE_MATE_AV_BASE       :: dagda.Object_Id(8_100) // 8_100 .. 8_119
ID_SIDE_MATE_INIT_BASE     :: dagda.Object_Id(8_120) // 8_120 .. 8_139
ID_SIDE_MATE_DOT_BASE      :: dagda.Object_Id(8_140) // 8_140 .. 8_159
ID_SIDE_MATE_BTN_BASE      :: dagda.Object_Id(8_160) // 8_160 .. 8_179

Presence :: enum {
	Offline,
	Active,
	Away,
}

Sidebar_Teammates :: struct {
	count:     int,
	id_bufs:   [MAX_SIDEBAR_TEAMMATES][64]u8,
	id_lens:   [MAX_SIDEBAR_TEAMMATES]int,
	labels:    [MAX_SIDEBAR_TEAMMATES][96]u8,
	init_bufs: [MAX_SIDEBAR_TEAMMATES][8]u8,
}

// Counts any input as activity, and tells the server the person is back if they
// had gone away. Runs on the host thread.
note_user_activity :: proc(app: ^Desktop_App) {
	app.last_input_unix = protocol.now_unix()
	client.ws_client_set_away(&app.ws, false)
}

// Called from the host timer: reports away once there has been no input for
// AWAY_AFTER_SECONDS, and treats the window coming to the front as activity.
check_user_idle :: proc(app: ^Desktop_App, window_focused: bool, now: i64) {
	if window_focused && !app.window_was_focused {
		note_user_activity(app)
	}
	app.window_was_focused = window_focused
	if app.last_input_unix == 0 {
		app.last_input_unix = now
		return
	}
	if now - app.last_input_unix >= AWAY_AFTER_SECONDS {
		client.ws_client_set_away(&app.ws, true)
	}
}

// Caller holds app.client_state.mu.
actor_presence_locked :: proc(app: ^Desktop_App, actor_id: string) -> Presence {
	if actor_id == "" || !app.client_state.online_actor_ids[actor_id] {
		return .Offline
	}
	if client.actor_is_away_locked(&app.client_state, actor_id) {
		return .Away
	}
	return .Active
}

presence_label :: proc(p: Presence) -> string {
	switch p {
	case .Active:  return "Active"
	case .Away:    return "Away"
	case .Offline: return "Offline"
	}
	return "Offline"
}

// A presence dot: filled green when active, a green ring when away, grey when
// offline. `cutout` is the colour behind the dot, drawn as a border so the dot
// stands apart from an avatar it overlaps.
add_presence_dot :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	id: dagda.Object_Id,
	role: string,
	bounds: dagda.Rect,
	p: Presence,
	cutout: dagda.Color,
	cutout_width: f32 = 0,
) {
	t := app.theme
	r := bounds.width / 2
	switch p {
	case .Active:
		add_rect(app, c, id, role, bounds, t.online_green, cutout, cutout_width, r)
	case .Offline:
		add_rect(app, c, id, role, bounds, t.text_muted, cutout, cutout_width, r)
	case .Away:
		ring := max(bounds.width / 4, 1.5)
		add_rect(app, c, id, role, bounds, cutout if cutout.a > 0 else t.bg_sidebar, t.online_green, ring, r)
	}
}

// The other person in a 1:1 DM, from its key ("dm:<id>,<id>"). Empty for group
// DMs and DMs with yourself.
dm_peer_id :: proc(dm_key, me_id: string) -> string {
	ids := strings.trim_prefix(dm_key, "dm:")
	if ids == dm_key || ids == "" {
		return ""
	}
	a, _, b := strings.partition(ids, ",")
	if b == "" || strings.contains(b, ",") {
		return ""
	}
	if a == me_id {
		return b
	}
	if b == me_id {
		return a
	}
	return ""
}

// People in the workspace you haven't messaged yet: active humans other than you
// with no 1:1 DM open, online first, then by name. Caller holds the state lock.
collect_sidebar_teammates :: proc(
	actors: []protocol.Actor,
	channels: []protocol.Channel,
	me_id: string,
	online: map[string]bool,
	allocator := context.temp_allocator,
) -> []protocol.Actor {
	has_dm := make(map[string]bool, 16, context.temp_allocator)
	for ch in channels {
		if ch.kind == "dm" {
			if peer := dm_peer_id(ch.dm_key, me_id); peer != "" {
				has_dm[peer] = true
			}
		}
	}
	out := make([dynamic]protocol.Actor, 0, len(actors), allocator)
	for a in actors {
		if a.kind != "human" || a.status != "active" || a.id == me_id || has_dm[a.id] {
			continue
		}
		append(&out, a)
	}
	Sort_Ctx :: struct {
		online: map[string]bool,
	}
	ctx := Sort_Ctx{online}
	context.user_ptr = &ctx
	slice.sort_by(out[:], proc(a, b: protocol.Actor) -> bool {
		on := (^Sort_Ctx)(context.user_ptr).online
		if on[a.id] != on[b.id] {
			return on[a.id]
		}
		an := a.display_name if a.display_name != "" else a.handle
		bn := b.display_name if b.display_name != "" else b.handle
		return strings.to_lower(an, context.temp_allocator) < strings.to_lower(bn, context.temp_allocator)
	})
	return out[:]
}

// Clicking a teammate opens (or starts) a DM with them.
handle_sidebar_teammate_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	slot := -1
	n := dagda.Object_Id(app.side_mates.count)
	switch {
	case id >= ID_SIDE_MATE_BTN_BASE && id < ID_SIDE_MATE_BTN_BASE + n:
		slot = int(id - ID_SIDE_MATE_BTN_BASE)
	case id >= ID_SIDE_MATE_AV_BASE && id < ID_SIDE_MATE_AV_BASE + n:
		slot = int(id - ID_SIDE_MATE_AV_BASE)
	}
	if slot < 0 || app.side_mates.id_lens[slot] == 0 {
		return false
	}
	aid := string(app.side_mates.id_bufs[slot][:app.side_mates.id_lens[slot]])
	_ = cancel_editing_message(app, focus_composer = false)
	enqueue_job(app, {kind = .Create_DM, str1 = aid})
	return true
}

// Whether someone other than you is typing in a channel right now. Caller holds
// app.client_state.mu (state_active_typers takes the lock itself).
channel_has_typers_locked :: proc(app: ^Desktop_App, channel_id: string, now: i64) -> bool {
	list, ok := app.client_state.typing_by_channel[channel_id]
	if !ok {
		return false
	}
	me := app.client_state.me.id if app.client_state.has_me else ""
	for e in list {
		if e.expires_at > now && e.actor_id != me {
			return true
		}
	}
	return false
}
