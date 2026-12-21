package client

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"

import "awen:protocol"

TYPING_TTL_SECONDS :: i64(5)

Typing_Entry :: struct {
	actor_id:   string,
	label:      string,
	channel_id: string,
	expires_at: i64,
}

Active_Typer :: struct {
	actor_id: string,
	label:    string,
}

Client_Notification_Kind :: enum {
	Message,
	Thread_Reply,
	Jam_Started,
	Reminder,
}

// Thread-safe desktop client state store designed for 60fps UI loops (Dagda).
// Mutated by REST loaders and the background WebSocket thread; `version` increments
// on every mutation so the UI only re-lays out when data actually changes.
Client_State :: struct {
	mu:                    sync.Mutex,
	version:               u64,
	me:                    protocol.Actor,
	has_me:                bool,
	workspaces:            [dynamic]protocol.Workspace,
	active_workspace_id:   string,
	actors:                [dynamic]protocol.Actor,
	channels:              [dynamic]protocol.Channel,
	active_channel_id:     string,
	messages_by_channel:     map[string][dynamic]protocol.Message,
	has_more_by_channel:     map[string]bool,
	thread_messages_by_root: map[string][dynamic]protocol.Message,
	active_thread_root_id:   string,
	reactions_by_msg:        map[string][dynamic]protocol.Reaction,
	unread_by_channel:       map[string]int,
	active_jam_by_channel:   map[string]protocol.Jam,
	// #37 Native Syncs: live + loaded transcript segments keyed by jam_id.
	transcripts_by_jam:      map[string][dynamic]protocol.Jam_Transcript,
	online_actor_ids:        map[string]bool,
	// Online people who aren't using Awen right now (every one of their windows idle).
	away_actor_ids:          map[string]bool,
	starred_channel_ids:     map[string]bool,
	notif_level_by_channel:  map[string]string,
	bookmarked_message_ids:  map[string]bool,
	pins_by_channel:            map[string][dynamic]protocol.Pinned_Item,
	custom_emoji:               map[string]protocol.Custom_Emoji,
	typing_by_channel:          map[string][dynamic]Typing_Entry,
	typing_by_thread:           map[string][dynamic]Typing_Entry,
	channel_unread_divider_seq: map[string]i64,
	pending_actors_refresh:     bool,
	pending_channels_refresh:   bool,
	threads:                    [dynamic]protocol.Thread_Summary,
	activity:                   [dynamic]protocol.Activity_Item,
	bookmarks:                  [dynamic]protocol.Bookmark_Item,
	// #33 Status & Reminders
	reminders:                  [dynamic]protocol.Reminder,
	dnd_until:                  i64,
	visioffice_orgs:            bool,
	accounts_console_url:       string,
	ws_status:                  WS_Status,
	last_error:                 string,
	// #59 Agents: profiles, paused state, external clients, live status, drafts, suggestions
	agent_profiles_by_id:       map[string]protocol.Agent_Profile,
	paused_agent_ids:           map[string]bool,
	agent_clients_by_id:        map[string]string,
	agent_statuses_by_channel:  map[string][dynamic]protocol.Agent_Status,
	drafts_by_channel:          map[string][dynamic]protocol.Agent_Draft,
	suggestions_by_channel:     map[string][dynamic]protocol.Agent_Suggestion,
	// Latest incoming notification event for desktop OS toast delivery.
	notification_seq:             u64,
	notification_kind:            Client_Notification_Kind,
	notification_title:           string,
	notification_body:            string,
	notification_channel_id:      string,
	notification_author_name:     string,
	notification_is_dm:           bool,
	notification_is_mention:      bool,
	notification_is_thread_reply: bool,
	notification_is_jam:          bool,
}

state_init :: proc(st: ^Client_State) {
	st^ = {}
	st.workspaces = make([dynamic]protocol.Workspace)
	st.actors = make([dynamic]protocol.Actor)
	st.channels = make([dynamic]protocol.Channel)
	st.messages_by_channel = make(map[string][dynamic]protocol.Message)
	st.has_more_by_channel = make(map[string]bool)
	st.thread_messages_by_root = make(map[string][dynamic]protocol.Message)
	st.reactions_by_msg = make(map[string][dynamic]protocol.Reaction)
	st.unread_by_channel = make(map[string]int)
	st.active_jam_by_channel = make(map[string]protocol.Jam)
	st.transcripts_by_jam = make(map[string][dynamic]protocol.Jam_Transcript)
	st.online_actor_ids = make(map[string]bool)
	st.away_actor_ids = make(map[string]bool)
	st.starred_channel_ids = make(map[string]bool)
	st.notif_level_by_channel = make(map[string]string)
	st.bookmarked_message_ids = make(map[string]bool)
	st.pins_by_channel = make(map[string][dynamic]protocol.Pinned_Item)
	st.custom_emoji = make(map[string]protocol.Custom_Emoji)
	st.typing_by_channel = make(map[string][dynamic]Typing_Entry)
	st.typing_by_thread = make(map[string][dynamic]Typing_Entry)
	st.channel_unread_divider_seq = make(map[string]i64)
	st.threads = make([dynamic]protocol.Thread_Summary)
	st.activity = make([dynamic]protocol.Activity_Item)
	st.bookmarks = make([dynamic]protocol.Bookmark_Item)
	// #33 Status & Reminders
	st.reminders = make([dynamic]protocol.Reminder)
	// #59 Agents
	st.agent_profiles_by_id = make(map[string]protocol.Agent_Profile)
	st.paused_agent_ids = make(map[string]bool)
	st.agent_clients_by_id = make(map[string]string)
	st.agent_statuses_by_channel = make(map[string][dynamic]protocol.Agent_Status)
	st.drafts_by_channel = make(map[string][dynamic]protocol.Agent_Draft)
	st.suggestions_by_channel = make(map[string][dynamic]protocol.Agent_Suggestion)
}

state_destroy :: proc(st: ^Client_State) {
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	delete(st.workspaces)
	delete(st.actors)
	delete(st.channels)
	for _, list in st.messages_by_channel {
		delete(list)
	}
	delete(st.messages_by_channel)
	delete(st.has_more_by_channel)
	for _, list in st.thread_messages_by_root {
		delete(list)
	}
	delete(st.thread_messages_by_root)
	for _, list in st.reactions_by_msg {
		delete(list)
	}
	delete(st.reactions_by_msg)
	delete(st.unread_by_channel)
	delete(st.active_jam_by_channel)
	for k, list in st.transcripts_by_jam {
		for item in list {
			destroy_jam_transcript(item)
		}
		delete(list)
		if len(k) > 0 {
			delete(k)
		}
	}
	delete(st.transcripts_by_jam)
	delete(st.online_actor_ids)
	clear_away_locked(st)
	delete(st.away_actor_ids)
	delete(st.starred_channel_ids)
	delete(st.notif_level_by_channel)
	delete(st.bookmarked_message_ids)
	for _, list in st.pins_by_channel {
		delete(list)
	}
	delete(st.pins_by_channel)
	delete(st.custom_emoji)
	for k, list in st.typing_by_channel {
		for entry in list {
			destroy_typing_entry(entry)
		}
		delete(list)
		if len(k) > 0 {
			delete(k)
		}
	}
	delete(st.typing_by_channel)
	for k, list in st.typing_by_thread {
		for entry in list {
			destroy_typing_entry(entry)
		}
		delete(list)
		if len(k) > 0 {
			delete(k)
		}
	}
	delete(st.typing_by_thread)
	delete(st.channel_unread_divider_seq)
	delete(st.threads)
	delete(st.activity)
	delete(st.bookmarks)
	// #33 Status & Reminders
	delete(st.reminders)
	// #59 Agents
	clear_agent_state_locked(st)
	delete(st.agent_profiles_by_id)
	delete(st.paused_agent_ids)
	delete(st.agent_clients_by_id)
	delete(st.agent_statuses_by_channel)
	delete(st.drafts_by_channel)
	delete(st.suggestions_by_channel)
	if st.accounts_console_url != "" {
		delete(st.accounts_console_url)
	}
}

@(private)
destroy_typing_entry :: proc(entry: Typing_Entry) {
	if len(entry.actor_id) > 0 {
		delete(entry.actor_id)
	}
	if len(entry.label) > 0 {
		delete(entry.label)
	}
	if len(entry.channel_id) > 0 {
		delete(entry.channel_id)
	}
}

@(private)
upsert_typing_entry_locked :: proc(
	table: ^map[string][dynamic]Typing_Entry,
	scope_key: string,
	channel_id: string,
	actor_id: string,
	label: string,
	now: i64,
	exp: i64,
) {
	list, has := table^[scope_key]
	if !has {
		list = make([dynamic]Typing_Entry)
	}
	found := false
	for i := len(list) - 1; i >= 0; i -= 1 {
		if list[i].actor_id == actor_id {
			list[i].expires_at = exp
			if list[i].label != label {
				if len(list[i].label) > 0 {
					delete(list[i].label)
				}
				list[i].label = strings.clone(label) if label != "" else ""
			}
			found = true
		} else if list[i].expires_at <= now {
			destroy_typing_entry(list[i])
			ordered_remove(&list, i)
		}
	}
	if !found {
		append(&list, Typing_Entry{
			actor_id   = strings.clone(actor_id),
			label      = strings.clone(label) if label != "" else "",
			channel_id = strings.clone(channel_id) if channel_id != "" else "",
			expires_at = exp,
		})
	}
	if !has {
		table^[strings.clone(scope_key)] = list
	} else {
		table^[scope_key] = list
	}
}

@(private)
clear_typer_from_map_locked :: proc(table: ^map[string][dynamic]Typing_Entry, scope_key, actor_id: string) -> bool {
	if scope_key == "" || actor_id == "" {
		return false
	}
	list, ok := table^[scope_key]
	if !ok {
		return false
	}
	removed := false
	for i := len(list) - 1; i >= 0; i -= 1 {
		if list[i].actor_id == actor_id {
			destroy_typing_entry(list[i])
			ordered_remove(&list, i)
			removed = true
		}
	}
	if removed {
		table^[scope_key] = list
	}
	return removed
}

@(private)
clear_typer_locked :: proc(st: ^Client_State, channel_id, actor_id: string) -> bool {
	return clear_typer_from_map_locked(&st.typing_by_channel, channel_id, actor_id)
}

@(private)
clear_thread_typer_locked :: proc(st: ^Client_State, thread_root_id, actor_id: string) -> bool {
	return clear_typer_from_map_locked(&st.typing_by_thread, thread_root_id, actor_id)
}

@(private)
clear_channel_thread_typers_locked :: proc(st: ^Client_State, channel_id, actor_id: string) -> bool {
	if channel_id == "" || actor_id == "" {
		return false
	}
	removed := false
	for _, &list in st.typing_by_thread {
		for i := len(list) - 1; i >= 0; i -= 1 {
			if list[i].actor_id == actor_id && list[i].channel_id == channel_id {
				destroy_typing_entry(list[i])
				ordered_remove(&list, i)
				removed = true
			}
		}
	}
	return removed
}

@(private)
active_typers_from_map :: proc(
	st: ^Client_State,
	table: ^map[string][dynamic]Typing_Entry,
	scope_key: string,
	now_unix: i64,
	allocator := context.temp_allocator,
) -> []Active_Typer {
	if scope_key == "" {
		return nil
	}
	now := now_unix if now_unix > 0 else protocol.now_unix()
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)

	list, ok := table^[scope_key]
	if !ok || len(list) == 0 {
		return nil
	}

	pruned := false
	for i := len(list) - 1; i >= 0; i -= 1 {
		entry := list[i]
		if entry.expires_at <= now || (st.has_me && entry.actor_id == st.me.id) {
			destroy_typing_entry(entry)
			ordered_remove(&list, i)
			pruned = true
		}
	}
	if pruned {
		table^[scope_key] = list
		bump_version_locked(st)
	}
	if len(list) == 0 {
		return nil
	}
	out := make([dynamic]Active_Typer, 0, len(list), allocator)
	for entry in list {
		append(&out, Active_Typer{
			actor_id = strings.clone(entry.actor_id, allocator),
			label    = strings.clone(entry.label, allocator) if entry.label != "" else "",
		})
	}
	return out[:]
}

// Returns active (non-expired) channel-level typers (with optional agent labels) for `channel_id`.
state_active_channel_typers :: proc(
	st: ^Client_State,
	channel_id: string,
	now_unix: i64 = 0,
	allocator := context.temp_allocator,
) -> []Active_Typer {
	return active_typers_from_map(st, &st.typing_by_channel, channel_id, now_unix, allocator)
}

// Returns active (non-expired) thread-scoped typers (with optional agent labels) for `thread_root_id`.
state_active_thread_typers :: proc(
	st: ^Client_State,
	thread_root_id: string,
	now_unix: i64 = 0,
	allocator := context.temp_allocator,
) -> []Active_Typer {
	return active_typers_from_map(st, &st.typing_by_thread, thread_root_id, now_unix, allocator)
}

// Returns active (non-expired) typing actor IDs for `channel_id`, pruning expired entries and excluding `me.id`.
state_active_typers :: proc(
	st: ^Client_State,
	channel_id: string,
	now_unix: i64 = 0,
	allocator := context.temp_allocator,
) -> []string {
	entries := state_active_channel_typers(st, channel_id, now_unix, context.temp_allocator)
	if len(entries) == 0 {
		return nil
	}
	out := make([dynamic]string, 0, len(entries), allocator)
	for entry in entries {
		append(&out, strings.clone(entry.actor_id, allocator))
	}
	return out[:]
}

// Prunes expired typing entries across all channels and threads. Returns true if any entry expired.
state_prune_expired_typers :: proc(st: ^Client_State, now_unix: i64 = 0) -> bool {
	now := now_unix if now_unix > 0 else protocol.now_unix()
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)

	pruned := false
	for _, &list in st.typing_by_channel {
		for i := len(list) - 1; i >= 0; i -= 1 {
			if list[i].expires_at <= now || (st.has_me && list[i].actor_id == st.me.id) {
				destroy_typing_entry(list[i])
				ordered_remove(&list, i)
				pruned = true
			}
		}
	}
	for _, &list in st.typing_by_thread {
		for i := len(list) - 1; i >= 0; i -= 1 {
			if list[i].expires_at <= now || (st.has_me && list[i].actor_id == st.me.id) {
				destroy_typing_entry(list[i])
				ordered_remove(&list, i)
				pruned = true
			}
		}
	}
	if pruned {
		bump_version_locked(st)
	}
	return pruned
}

state_clear_unread_divider :: proc(st: ^Client_State, channel_id: string) {
	if channel_id == "" {
		return
	}
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	if channel_id in st.channel_unread_divider_seq {
		delete_key(&st.channel_unread_divider_seq, channel_id)
		bump_version_locked(st)
	}
}

state_total_unread :: proc(st: ^Client_State) -> int {
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	total := 0
	for cid, cnt in st.unread_by_channel {
		if st.notif_level_by_channel[cid] == "muted" {
			continue
		}
		if cnt > 0 {
			total += cnt
		}
	}
	return total
}

state_version :: proc(st: ^Client_State) -> u64 {
	return sync.atomic_load(&st.version)
}

@(private)
bump_version_locked :: proc(st: ^Client_State) {
	sync.atomic_add(&st.version, 1)
}

state_set_ws_status :: proc(st: ^Client_State, status: WS_Status) {
	sync.mutex_lock(&st.mu)
	st.ws_status = status
	bump_version_locked(st)
	sync.mutex_unlock(&st.mu)
}

// Loads only the critical workspace data (identity, workspaces, actors, channels) so the UI
// can render and switch workspaces immediately without waiting on secondary endpoints.
state_load_workspace_core :: proc(st: ^Client_State, api: ^API_Client, workspace_id := "") -> (ws_id: string, external_org_id: string, err: string) {
	me_res, merr := api_get_me(api, workspace_override = workspace_id)
	if merr != "" {
		return "", "", merr
	}
	ws_id = me_res.workspace.id
	external_org_id = me_res.workspace.external_org_id
	api_client_set_workspace(api, ws_id)

	actors, aerr := api_list_actors(api, ws_id)
	if aerr != "" {
		return "", "", aerr
	}
	channels, cerr := api_list_channels(api, ws_id)
	if cerr != "" {
		return "", "", cerr
	}

	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)

	st.me = me_res.actor
	st.has_me = true
	st.active_workspace_id = ws_id
	st.dnd_until = me_res.actor.dnd_until

	clear(&st.workspaces)
	if len(me_res.workspaces) > 0 {
		for w in me_res.workspaces {
			append(&st.workspaces, w)
		}
	} else {
		append(&st.workspaces, me_res.workspace)
	}

	clear(&st.actors)
	for a in actors {
		append(&st.actors, a)
	}

	clear(&st.channels)
	clear(&st.unread_by_channel)
	for ch in channels {
		append(&st.channels, ch)
		if ch.unread_count > 0 {
			st.unread_by_channel[ch.id] = int(ch.unread_count)
		}
	}

	clear(&st.online_actor_ids)
	clear_away_locked(st)
	if st.has_me {
		st.online_actor_ids[st.me.id] = true
	}
	clear(&st.starred_channel_ids)
	clear(&st.notif_level_by_channel)
	clear(&st.bookmarks)
	clear(&st.bookmarked_message_ids)
	clear(&st.reminders)
	clear(&st.custom_emoji)
	for k, list in st.typing_by_channel {
		for entry in list {
			destroy_typing_entry(entry)
		}
		delete(list)
		if len(k) > 0 {
			delete(k)
		}
	}
	clear(&st.typing_by_channel)
	for k, list in st.typing_by_thread {
		for entry in list {
			destroy_typing_entry(entry)
		}
		delete(list)
		if len(k) > 0 {
			delete(k)
		}
	}
	clear(&st.typing_by_thread)
	clear(&st.channel_unread_divider_seq)
	// #59 Agents: clear workspace-scoped agent caches
	clear_agent_state_locked(st)
	st.pending_actors_refresh = false
	st.pending_channels_refresh = false

	bump_version_locked(st)
	return ws_id, external_org_id, ""
}

// Hydrates secondary workspace data (presence, stars, notification prefs, bookmarks, reminders,
// custom emoji, and auth console metadata) after core workspace/channel rendering is already live.
state_hydrate_workspace_extras :: proc(st: ^Client_State, api: ^API_Client, ws_id: string, external_org_id := "") {
	if ws_id == "" {
		return
	}
	pres_res, _ := api_get_presence_full(api, ws_id)
	defer free_presence_full_response(&pres_res)
	online_ids := pres_res.online_actor_ids
	starred_ids, _ := api_list_stars(api)
	notif_prefs, _ := api_get_notification_prefs(api)
	bookmarks, _ := api_list_bookmarks(api)
	reminders, _ := api_list_reminders(api)
	custom_emoji, _ := api_list_custom_emoji(api, ws_id)
	auth_sess, _ := api_auth_session(api, context.temp_allocator)
	resolved_acc_url := resolve_accounts_console_url(
		api.base_url,
		auth_sess,
		external_org_id,
		context.temp_allocator,
	)

	// #59 Agents: collect active agent actor IDs and prefetch their profiles for role summaries / badges.
	agent_ids := make([dynamic]string, 0, 8, context.temp_allocator)
	sync.mutex_lock(&st.mu)
	if st.active_workspace_id == ws_id {
		for a in st.actors {
			if a.kind == "agent" && a.status == "active" {
				append(&agent_ids, strings.clone(a.id, context.temp_allocator))
			}
		}
	}
	sync.mutex_unlock(&st.mu)
	fetched_profiles := make([dynamic]protocol.Agent_Profile, 0, len(agent_ids), context.temp_allocator)
	defer {
		for prof in fetched_profiles {
			free_agent_profile(prof)
		}
	}
	for aid in agent_ids {
		if prof, perr := api_get_agent_profile(api, aid); perr == "" && prof.actor_id != "" {
			append(&fetched_profiles, prof)
		} else {
			free_agent_profile(prof)
		}
	}

	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)

	// Guard against stale hydration if the user already switched workspaces again.
	if st.active_workspace_id != ws_id {
		return
	}

	if notif_prefs.dnd_until > 0 {
		st.dnd_until = notif_prefs.dnd_until
	}
	st.visioffice_orgs = auth_sess.visioffice_orgs
	if st.accounts_console_url != "" {
		delete(st.accounts_console_url)
		st.accounts_console_url = ""
	}
	if resolved_acc_url != "" {
		st.accounts_console_url = strings.clone(resolved_acc_url)
	}

	clear(&st.online_actor_ids)
	for oid in online_ids {
		if oid != "" && !(oid in st.online_actor_ids) {
			st.online_actor_ids[strings.clone(oid)] = true
		}
	}
	clear_away_locked(st)
	for aid in pres_res.away_actor_ids {
		set_away_locked(st, aid, true)
	}
	if st.has_me {
		st.online_actor_ids[st.me.id] = true
	}

	// #59 Agents: hydrate paused agents, external clients, and prefetched profiles.
	for k in st.paused_agent_ids {
		if len(k) > 0 {
			delete(k)
		}
	}
	clear(&st.paused_agent_ids)
	for pid in pres_res.paused_agent_ids {
		if pid != "" && !(pid in st.paused_agent_ids) {
			st.paused_agent_ids[strings.clone(pid)] = true
		}
	}
	for k, v in st.agent_clients_by_id {
		if len(k) > 0 {
			delete(k)
		}
		if len(v) > 0 {
			delete(v)
		}
	}
	clear(&st.agent_clients_by_id)
	for aid, cname in pres_res.agent_clients {
		if aid != "" && cname != "" {
			if old_cn, exists := st.agent_clients_by_id[aid]; exists {
				if len(old_cn) > 0 {
					delete(old_cn)
				}
				st.agent_clients_by_id[aid] = strings.clone(cname)
			} else {
				st.agent_clients_by_id[strings.clone(aid)] = strings.clone(cname)
			}
		}
	}
	for prof in fetched_profiles {
		set_agent_profile_locked(st, prof)
	}

	clear(&st.starred_channel_ids)
	for sid in starred_ids {
		st.starred_channel_ids[sid] = true
	}

	clear(&st.notif_level_by_channel)
	for pref in notif_prefs.channels {
		st.notif_level_by_channel[pref.channel_id] = pref.level
	}

	clear(&st.bookmarks)
	clear(&st.bookmarked_message_ids)
	for bm in bookmarks {
		append(&st.bookmarks, bm)
		st.bookmarked_message_ids[bm.message_id] = true
	}

	clear(&st.reminders)
	for rem in reminders {
		append(&st.reminders, rem)
	}

	clear(&st.custom_emoji)
	for ce in custom_emoji {
		if ce.shortcode != "" {
			st.custom_emoji[ce.shortcode] = ce
		}
	}

	bump_version_locked(st)
}

// Loads workspace metadata, actors, channels, and unread counts into Client_State.
state_load_workspace :: proc(st: ^Client_State, api: ^API_Client, workspace_id := "") -> string {
	ws_id, ext_org_id, err := state_load_workspace_core(st, api, workspace_id)
	if err != "" {
		return err
	}
	state_hydrate_workspace_extras(st, api, ws_id, ext_org_id)
	return ""
}

// Selects a channel, fetches recent messages + hydrated reactions, and optionally marks it read.
state_select_channel :: proc(st: ^Client_State, api: ^API_Client, channel_id: string, mark_read := true) -> string {
	page, err := api_list_messages_page(api, channel_id, limit = 60)
	if err != "" {
		return err
	}
	msgs := page.messages

	// Commit messages & channel selection BEFORE fetching secondary channel extras (pins, drafts,
	// suggestions, live agent statuses) so the timeline updates immediately on channel switch.
	last_seq: i64 = 0
	sync.mutex_lock(&st.mu)
	if st.active_channel_id != "" && st.active_channel_id != channel_id && mark_read {
		delete_key(&st.channel_unread_divider_seq, st.active_channel_id)
	}
	prior_unread := st.unread_by_channel[channel_id]
	st.active_channel_id = strings.clone(channel_id)
	st.has_more_by_channel[strings.clone(channel_id)] = page.has_more
	if mark_read {
		delete_key(&st.unread_by_channel, channel_id)
	}

	if prior_unread > 0 && len(msgs) > 0 {
		from_others := make([dynamic]protocol.Message, 0, len(msgs), context.temp_allocator)
		for m in msgs {
			if m.deleted_at > 0 {
				continue
			}
			if !st.has_me || m.author_id != st.me.id {
				append(&from_others, m)
			}
		}
		first_unread: protocol.Message
		has_first := false
		if len(from_others) > 0 {
			target_idx := max(0, len(from_others) - prior_unread)
			first_unread = from_others[target_idx]
			has_first = true
		} else {
			target_idx := max(0, len(msgs) - prior_unread)
			first_unread = msgs[target_idx]
			has_first = true
		}
		if has_first {
			watermark := max(first_unread.seq - 1, i64(0))
			if channel_id in st.channel_unread_divider_seq {
				st.channel_unread_divider_seq[channel_id] = watermark
			} else {
				st.channel_unread_divider_seq[strings.clone(channel_id)] = watermark
			}
		}
	} else {
		delete_key(&st.channel_unread_divider_seq, channel_id)
	}

	if existing, has := st.messages_by_channel[channel_id]; has {
		clear(&existing)
		for m in msgs {
			append(&existing, m)
			if m.seq > last_seq {
				last_seq = m.seq
			}
		}
		st.messages_by_channel[channel_id] = existing
	} else {
		list := make([dynamic]protocol.Message, 0, len(msgs))
		for m in msgs {
			append(&list, m)
			if m.seq > last_seq {
				last_seq = m.seq
			}
		}
		st.messages_by_channel[strings.clone(channel_id)] = list
	}

	for m in msgs {
		if len(m.reactions) > 0 {
			rlist := make([dynamic]protocol.Reaction, 0, len(m.reactions))
			for rx in m.reactions {
				append(&rlist, rx)
			}
			if old, had := st.reactions_by_msg[m.id]; had {
				delete(old)
			}
			st.reactions_by_msg[strings.clone(m.id)] = rlist
		}
	}
	bump_version_locked(st)
	sync.mutex_unlock(&st.mu)

	pins, _ := api_list_channel_pins(api, channel_id)
	// #59 Agents: fetch pending drafts, suggestions, and active live statuses for this channel.
	drafts, _ := api_list_channel_drafts(api, channel_id)
	defer {
		for d in drafts {
			free_agent_draft(d)
		}
		delete(drafts)
	}
	suggestions, _ := api_list_channel_suggestions(api, channel_id)
	defer {
		for sg in suggestions {
			free_agent_suggestion(sg)
		}
		delete(suggestions)
	}
	agent_statuses, _ := api_list_channel_agent_statuses(api, channel_id)
	defer {
		for ast in agent_statuses {
			free_agent_status(ast)
		}
		delete(agent_statuses)
	}

	sync.mutex_lock(&st.mu)
	plist := make([dynamic]protocol.Pinned_Item, 0, len(pins))
	for p in pins {
		append(&plist, p)
	}
	if old_p, had_p := st.pins_by_channel[channel_id]; had_p {
		delete(old_p)
		st.pins_by_channel[channel_id] = plist
	} else {
		st.pins_by_channel[strings.clone(channel_id)] = plist
	}

	// #59/#115 Agents: store visible drafts (pending/sending/failed), pending suggestions, and active live statuses (owned clones).
	dlist := make([dynamic]protocol.Agent_Draft, 0, len(drafts))
	for d in drafts {
		if is_draft_visible(d.state) {
			append(&dlist, clone_agent_draft(d))
		}
	}
	if old_d, had_d := st.drafts_by_channel[channel_id]; had_d {
		for od in old_d {
			free_agent_draft(od)
		}
		delete(old_d)
		st.drafts_by_channel[channel_id] = dlist
	} else {
		st.drafts_by_channel[strings.clone(channel_id)] = dlist
	}

	slist := make([dynamic]protocol.Agent_Suggestion, 0, len(suggestions))
	for sg in suggestions {
		if sg.state == "pending" {
			append(&slist, clone_agent_suggestion(sg))
		}
	}
	if old_s, had_s := st.suggestions_by_channel[channel_id]; had_s {
		for os in old_s {
			free_agent_suggestion(os)
		}
		delete(old_s)
		st.suggestions_by_channel[channel_id] = slist
	} else {
		st.suggestions_by_channel[strings.clone(channel_id)] = slist
	}

	stlist := make([dynamic]protocol.Agent_Status, 0, len(agent_statuses))
	for ast in agent_statuses {
		if ast.state != "" && ast.state != "idle" {
			append(&stlist, clone_agent_status(ast))
		}
	}
	if old_st, had_st := st.agent_statuses_by_channel[channel_id]; had_st {
		for ost in old_st {
			free_agent_status(ost)
		}
		delete(old_st)
		st.agent_statuses_by_channel[channel_id] = stlist
	} else {
		st.agent_statuses_by_channel[strings.clone(channel_id)] = stlist
	}

	bump_version_locked(st)
	sync.mutex_unlock(&st.mu)

	if mark_read && last_seq > 0 {
		_ = api_mark_read(api, channel_id, last_seq)
	}
	return ""
}

// Prepends older messages before the oldest currently loaded message sequence.
state_prepend_older_messages :: proc(st: ^Client_State, api: ^API_Client, channel_id: string, limit := 50) -> (added: int, err: string) {
	oldest_seq: i64 = 0
	sync.mutex_lock(&st.mu)
	if list, has := st.messages_by_channel[channel_id]; has && len(list) > 0 {
		oldest_seq = list[0].seq
	}
	sync.mutex_unlock(&st.mu)
	if oldest_seq <= 1 {
		return 0, ""
	}
	page, perr := api_list_messages_page(api, channel_id, before_seq = oldest_seq, limit = limit)
	if perr != "" {
		return 0, perr
	}
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	st.has_more_by_channel[channel_id] = page.has_more
	if len(page.messages) == 0 {
		bump_version_locked(st)
		return 0, ""
	}
	existing := st.messages_by_channel[channel_id]
	merged := make([dynamic]protocol.Message, 0, len(page.messages) + len(existing))
	seen := make(map[string]bool, len(existing), context.temp_allocator)
	for m in existing {
		seen[m.id] = true
	}
	for m in page.messages {
		if !(m.id in seen) {
			append(&merged, m)
			added += 1
		}
	}
	for m in existing {
		append(&merged, m)
	}
	delete(existing)
	st.messages_by_channel[channel_id] = merged
	bump_version_locked(st)
	return added, ""
}

state_load_thread :: proc(st: ^Client_State, api: ^API_Client, channel_id, thread_root_id: string) -> string {
	page, err := api_list_messages_page(api, channel_id, thread_root_id = thread_root_id, limit = 100)
	if err != "" {
		return err
	}
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	st.active_thread_root_id = strings.clone(thread_root_id)
	list := make([dynamic]protocol.Message, 0, len(page.messages))
	for m in page.messages {
		append(&list, m)
	}
	if old, had := st.thread_messages_by_root[thread_root_id]; had {
		delete(old)
		st.thread_messages_by_root[thread_root_id] = list
	} else {
		st.thread_messages_by_root[strings.clone(thread_root_id)] = list
	}
	bump_version_locked(st)
	return ""
}

// Applies a raw JSON WebSocket server frame (`{"op":"event",...}` or `{"op":"ephemeral",...}`) to Client_State.
state_apply_ws_frame :: proc(st: ^Client_State, raw_json: string) {
	Ephemeral_Payload :: struct {
		actor_id:       string `json:"actor_id"`,
		channel_id:     string `json:"channel_id"`,
		thread_root_id: string `json:"thread_root_id"`,
		label:          string `json:"label"`,
		online:         bool   `json:"online"`,
		away:           bool   `json:"away"`,
		state:          string `json:"state"`,
		detail:         string `json:"detail"`,
		updated_at:     i64    `json:"updated_at"`,
		expires_at:     i64    `json:"expires_at"`,
		client_name:    string `json:"client_name"`,
	}
	Frame :: struct {
		op:             string            `json:"op"`,
		type:           string            `json:"type"`,
		channel_id:     string            `json:"channel_id"`,
		thread_root_id: string            `json:"thread_root_id"`,
		actor_id:       string            `json:"actor_id"`,
		label:          string            `json:"label"`,
		online:         bool              `json:"online"`,
		away:           bool              `json:"away"`,
		state:          string            `json:"state"`,
		detail:         string            `json:"detail"`,
		client_name:    string            `json:"client_name"`,
		ts:             i64               `json:"ts"`,
		payload:        Ephemeral_Payload `json:"payload"`,
		event:          protocol.Event    `json:"event"`,
	}
	f: Frame
	if json.unmarshal(transmute([]byte)raw_json, &f, allocator = context.temp_allocator) != nil {
		return
	}
	if f.op == "ephemeral" {
		switch f.type {
		case "presence.updated":
			aid := f.payload.actor_id if f.payload.actor_id != "" else f.actor_id
			is_on := f.payload.online if f.payload.actor_id != "" else f.online
			is_away := f.payload.away if f.payload.actor_id != "" else f.away
			if aid != "" {
				sync.mutex_lock(&st.mu)
				if is_on {
					if aid in st.online_actor_ids {
						st.online_actor_ids[aid] = true
					} else {
						st.online_actor_ids[strings.clone(aid)] = true
					}
					request_unknown_actor_locked(st, aid)
					set_away_locked(st, aid, is_away)
				} else {
					delete_key(&st.online_actor_ids, aid)
					set_away_locked(st, aid, false)
				}
				bump_version_locked(st)
				sync.mutex_unlock(&st.mu)
			}

		case "typing", "typing.start":
			cid := f.channel_id if f.channel_id != "" else f.payload.channel_id
			aid := f.actor_id if f.actor_id != "" else f.payload.actor_id
			root_id := strings.trim_space(f.thread_root_id if f.thread_root_id != "" else f.payload.thread_root_id)
			lbl := strings.trim_space(f.label if f.label != "" else f.payload.label)
			if cid != "" && aid != "" {
				now := protocol.now_unix()
				exp := now + TYPING_TTL_SECONDS
				sync.mutex_lock(&st.mu)
				if !st.has_me || aid != st.me.id {
					if root_id != "" {
						upsert_typing_entry_locked(&st.typing_by_thread, root_id, cid, aid, lbl, now, exp)
					} else {
						upsert_typing_entry_locked(&st.typing_by_channel, cid, cid, aid, lbl, now, exp)
					}
					bump_version_locked(st)
				}
				sync.mutex_unlock(&st.mu)
			}

		// #59 Agents: live ephemeral agent status ("Scout is searching…")
		case "agent.status":
			cid := f.payload.channel_id if f.payload.channel_id != "" else f.channel_id
			aid := f.payload.actor_id if f.payload.actor_id != "" else f.actor_id
			st_str := f.payload.state if f.payload.state != "" else f.state
			if cid != "" && aid != "" && st_str != "" {
				now := protocol.now_unix()
				th_root := f.payload.thread_root_id if f.payload.thread_root_id != "" else f.thread_root_id
				det := f.payload.detail if f.payload.detail != "" else f.detail
				upd := f.payload.updated_at if f.payload.updated_at > 0 else (f.ts if f.ts > 0 else now)
				exp := f.payload.expires_at if f.payload.expires_at > 0 else (0 if st_str == "idle" else upd + AGENT_STATUS_DEFAULT_TTL_SECONDS)
				sync.mutex_lock(&st.mu)
				if upsert_agent_status_locked(st, protocol.Agent_Status{
					actor_id       = aid,
					channel_id     = cid,
					thread_root_id = th_root,
					state          = st_str,
					detail         = det,
					updated_at     = upd,
					expires_at     = exp,
				}) {
					bump_version_locked(st)
				}
				sync.mutex_unlock(&st.mu)
			}

		// #59 Agents: external MCP/CLI runtime identity ("Claude Code", "Codex", etc.)
		case "agent.client_updated":
			aid := f.payload.actor_id if f.payload.actor_id != "" else f.actor_id
			cname := f.payload.client_name if f.payload.client_name != "" else f.client_name
			if aid != "" {
				sync.mutex_lock(&st.mu)
				if cname == "" {
					delete_owned_str_key_str(&st.agent_clients_by_id, aid)
				} else if old_cn, has_cn := st.agent_clients_by_id[aid]; has_cn {
					if len(old_cn) > 0 {
						delete(old_cn)
					}
					st.agent_clients_by_id[aid] = strings.clone(cname)
				} else {
					st.agent_clients_by_id[strings.clone(aid)] = strings.clone(cname)
				}
				if prof, has := st.agent_profiles_by_id[aid]; has {
					if len(prof.client_name) > 0 {
						delete(prof.client_name)
					}
					prof.client_name = strings.clone(cname) if cname != "" else ""
					st.agent_profiles_by_id[aid] = prof
				}
				bump_version_locked(st)
				sync.mutex_unlock(&st.mu)
			}
		}
		return
	}
	if f.op != "event" {
		return
	}
	evt := f.event

	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)

	switch evt.type {
	case "workspace.updated":
		ws: protocol.Workspace
		if json.unmarshal(transmute([]byte)evt.payload_json, &ws) == nil && ws.id != "" {
			for &existing in st.workspaces {
				if existing.id == ws.id {
					existing.name = ws.name
					bump_version_locked(st)
					break
				}
			}
		}

	case "actor.updated":
		a: protocol.Actor
		if json.unmarshal(transmute([]byte)evt.payload_json, &a) == nil && a.id != "" {
			state_upsert_actor_locked(st, a)
		}

	case "actor.status_updated":
		Status_Payload :: struct {
			id:           string `json:"id"`,
			actor_id:     string `json:"actor_id"`,
			status_text:  string `json:"status_text"`,
			status_emoji: string `json:"status_emoji"`,
		}
		p: Status_Payload
		if json.unmarshal(transmute([]byte)evt.payload_json, &p) == nil {
			aid := p.actor_id if p.actor_id != "" else p.id
			if aid != "" {
				for &existing in st.actors {
					if existing.id == aid {
						existing.status_text = p.status_text
						existing.status_emoji = p.status_emoji
						break
					}
				}
				if st.has_me && st.me.id == aid {
					st.me.status_text = p.status_text
					st.me.status_emoji = p.status_emoji
				}
				bump_version_locked(st)
			}
		}

	case "actor.dnd_updated":
		Dnd_Payload :: struct {
			id:        string `json:"id"`,
			actor_id:  string `json:"actor_id"`,
			dnd_until: i64    `json:"dnd_until"`,
		}
		p: Dnd_Payload
		if json.unmarshal(transmute([]byte)evt.payload_json, &p, allocator = context.temp_allocator) == nil {
			aid := p.actor_id if p.actor_id != "" else p.id
			if aid != "" {
				for &existing in st.actors {
					if existing.id == aid {
						existing.dnd_until = p.dnd_until
						break
					}
				}
				if st.has_me && st.me.id == aid {
					st.dnd_until = p.dnd_until
					st.me.dnd_until = p.dnd_until
				}
				bump_version_locked(st)
			}
		}

	case "channel.created":
		ch: protocol.Channel
		if json.unmarshal(transmute([]byte)evt.payload_json, &ch) == nil {
			exists := false
			for existing in st.channels {
				if existing.id == ch.id {
					exists = true
					break
				}
			}
			if !exists {
				append(&st.channels, ch)
				bump_version_locked(st)
			}
		}

	case "channel.updated":
		ch: protocol.Channel
		if json.unmarshal(transmute([]byte)evt.payload_json, &ch) == nil {
			if ch.archived_at > 0 {
				for existing, idx in st.channels {
					if existing.id == ch.id {
						ordered_remove(&st.channels, idx)
						if st.active_channel_id == ch.id {
							st.active_channel_id = st.channels[0].id if len(st.channels) > 0 else ""
						}
						bump_version_locked(st)
						break
					}
				}
			} else {
				// #36 Admin Tabs & Custom Emoji: restore unarchived channels into sidebar if absent
				found := false
				for &existing in st.channels {
					if existing.id == ch.id {
						existing.name = ch.name
						existing.topic = ch.topic
						existing.archived_at = 0
						bump_version_locked(st)
						found = true
						break
					}
				}
				if !found && ch.id != "" {
					append(&st.channels, ch)
					bump_version_locked(st)
				}
			}
		}

	case "message.created":
		msg: protocol.Message
		if json.unmarshal(transmute([]byte)evt.payload_json, &msg) == nil {
			request_unknown_actor_locked(st, msg.author_id)
			if msg.thread_root_id != "" {
				cleared_th := clear_thread_typer_locked(st, msg.thread_root_id, msg.author_id)
				cleared_ch := msg.also_send_to_channel && clear_typer_locked(st, msg.channel_id, msg.author_id)
				if cleared_th || cleared_ch {
					bump_version_locked(st)
				}
			} else if clear_typer_locked(st, msg.channel_id, msg.author_id) {
				bump_version_locked(st)
			}
			if st.has_me && msg.author_id == st.me.id && (msg.channel_id in st.channel_unread_divider_seq) {
				delete_key(&st.channel_unread_divider_seq, msg.channel_id)
				bump_version_locked(st)
			}
			is_other := !st.has_me || msg.author_id != st.me.id
			is_dm := channel_is_dm_locked(st, msg.channel_id)
			is_mention := st.has_me && client_body_mentions_actor_or_broadcast(msg.body, st.me.handle)
			thread_emitted_notif := false

			if msg.thread_root_id != "" {
				// Append to thread reply list & bump parent reply_count.
				tlist, thas := st.thread_messages_by_root[msg.thread_root_id]
				if !thas {
					tlist = make([dynamic]protocol.Message)
				}
				tdup := false
				for tm in tlist {
					if tm.id == msg.id {
						tdup = true
						break
					}
				}
				if !tdup {
					participated := user_participates_in_thread_locked(st, msg.channel_id, msg.thread_root_id)
					append(&tlist, msg)
					if !thas {
						st.thread_messages_by_root[strings.clone(msg.thread_root_id)] = tlist
					} else {
						st.thread_messages_by_root[msg.thread_root_id] = tlist
					}
					if clist, chas := st.messages_by_channel[msg.channel_id]; chas {
						for &cm in clist {
							if cm.id == msg.thread_root_id {
								cm.reply_count += 1
								cm.last_reply_at = msg.created_at
								break
							}
						}
					}
					if is_other && !msg.also_send_to_channel && st.notif_level_by_channel[msg.channel_id] != "muted" {
						author_name := lookup_actor_name_locked(st, msg.author_id)
						st.notification_seq += 1
						st.notification_kind = .Thread_Reply
						st.notification_title = strings.clone(author_name)
						st.notification_author_name = st.notification_title
						st.notification_body = strings.clone(msg.body)
						st.notification_channel_id = strings.clone(msg.channel_id)
						st.notification_is_dm = is_dm
						st.notification_is_mention = is_mention
						st.notification_is_thread_reply = participated
						st.notification_is_jam = false
						thread_emitted_notif = true
					}
					bump_version_locked(st)
				}
			}
			if msg.thread_root_id == "" || msg.also_send_to_channel {
				list, has := st.messages_by_channel[msg.channel_id]
				if !has {
					list = make([dynamic]protocol.Message)
				}
				dup := false
				for m in list {
					if m.id == msg.id {
						dup = true
						break
					}
				}
				if !dup {
					append(&list, msg)
					if !has {
						st.messages_by_channel[strings.clone(msg.channel_id)] = list
					} else {
						st.messages_by_channel[msg.channel_id] = list
					}
					if msg.channel_id != st.active_channel_id && is_other {
						if msg.channel_id in st.unread_by_channel {
							st.unread_by_channel[msg.channel_id] = st.unread_by_channel[msg.channel_id] + 1
						} else {
							st.unread_by_channel[strings.clone(msg.channel_id)] = 1
						}
					}
					if !thread_emitted_notif && is_other && st.notif_level_by_channel[msg.channel_id] != "muted" {
						author_name := lookup_actor_name_locked(st, msg.author_id)
						participated := msg.thread_root_id != "" && user_participates_in_thread_locked(st, msg.channel_id, msg.thread_root_id)
						st.notification_seq += 1
						st.notification_kind = .Thread_Reply if msg.thread_root_id != "" else .Message
						st.notification_title = strings.clone(author_name)
						st.notification_author_name = st.notification_title
						st.notification_body = strings.clone(msg.body)
						st.notification_channel_id = strings.clone(msg.channel_id)
						st.notification_is_dm = is_dm
						st.notification_is_mention = is_mention
						st.notification_is_thread_reply = participated
						st.notification_is_jam = false
					}
					bump_version_locked(st)
				}
			}
		}

	case "message.updated":
		msg: protocol.Message
		if json.unmarshal(transmute([]byte)evt.payload_json, &msg) == nil {
			updated := false
			if list, has := st.messages_by_channel[msg.channel_id]; has {
				for &m in list {
					if m.id == msg.id {
						m = msg
						updated = true
						break
					}
				}
			}
			for _, tlist in st.thread_messages_by_root {
				for &tm in tlist {
					if tm.id == msg.id {
						tm = msg
						updated = true
						break
					}
				}
			}
			for &ts in st.threads {
				if ts.root.id == msg.id {
					ts.root = msg
					updated = true
				}
			}
			if updated {
				bump_version_locked(st)
			}
		}

	case "message.unfurls_updated":
		Unfurls_Payload :: struct {
			message_id: string                 `json:"message_id"`,
			channel_id: string                 `json:"channel_id"`,
			unfurls:    []protocol.Link_Unfurl `json:"unfurls"`,
		}
		p: Unfurls_Payload
		if json.unmarshal(transmute([]byte)evt.payload_json, &p) == nil && p.message_id != "" && p.channel_id != "" {
			updated := false
			if list, has := st.messages_by_channel[p.channel_id]; has {
				for &m in list {
					if m.id == p.message_id {
						m.unfurls = p.unfurls
						updated = true
						break
					}
				}
			}
			for _, tlist in st.thread_messages_by_root {
				for &tm in tlist {
					if tm.id == p.message_id {
						tm.unfurls = p.unfurls
						updated = true
						break
					}
				}
			}
			if plist, phas := st.pins_by_channel[p.channel_id]; phas {
				for &pin in plist {
					if pin.message_id == p.message_id {
						pin.message.unfurls = p.unfurls
						updated = true
						break
					}
				}
			}
			if updated {
				bump_version_locked(st)
			}
		}

	case "message.deleted":
		Del :: struct {
			message_id:     string `json:"message_id"`,
			channel_id:     string `json:"channel_id"`,
			thread_root_id: string `json:"thread_root_id"`,
		}
		d: Del
		if json.unmarshal(transmute([]byte)evt.payload_json, &d, allocator = context.temp_allocator) == nil {
			changed := false
			if list, has := st.messages_by_channel[d.channel_id]; has {
				for m, idx in list {
					if m.id == d.message_id {
						ordered_remove(&list, idx)
						st.messages_by_channel[d.channel_id] = list
						changed = true
						break
					}
				}
				if d.thread_root_id != "" {
					for &m in st.messages_by_channel[d.channel_id] {
						if m.id == d.thread_root_id && m.reply_count > 0 {
							m.reply_count -= 1
							changed = true
							break
						}
					}
				}
			}
			for _, &tlist in st.thread_messages_by_root {
				for tm, idx in tlist {
					if tm.id == d.message_id {
						ordered_remove(&tlist, idx)
						changed = true
						break
					}
				}
			}
			if plist, phas := st.pins_by_channel[d.channel_id]; phas {
				for pin, idx in plist {
					if pin.message_id == d.message_id {
						ordered_remove(&plist, idx)
						st.pins_by_channel[d.channel_id] = plist
						changed = true
						break
					}
				}
			}
			if changed {
				bump_version_locked(st)
			}
		}

	case "channel.pin_added":
		pin: protocol.Pinned_Item
		if json.unmarshal(transmute([]byte)evt.payload_json, &pin) == nil && pin.channel_id != "" && pin.message_id != "" {
			list, has := st.pins_by_channel[pin.channel_id]
			if !has {
				list = make([dynamic]protocol.Pinned_Item)
			}
			for existing, idx in list {
				if existing.message_id == pin.message_id {
					ordered_remove(&list, idx)
					break
				}
			}
			inject_at(&list, 0, pin)
			if !has {
				st.pins_by_channel[strings.clone(pin.channel_id)] = list
			} else {
				st.pins_by_channel[pin.channel_id] = list
			}
			bump_version_locked(st)
		}

	case "channel.pin_removed":
		Pin_Rem :: struct {
			channel_id: string `json:"channel_id"`,
			message_id: string `json:"message_id"`,
		}
		p: Pin_Rem
		if json.unmarshal(transmute([]byte)evt.payload_json, &p, allocator = context.temp_allocator) == nil && p.channel_id != "" && p.message_id != "" {
			if list, has := st.pins_by_channel[p.channel_id]; has {
				for existing, idx in list {
					if existing.message_id == p.message_id {
						ordered_remove(&list, idx)
						st.pins_by_channel[p.channel_id] = list
						bump_version_locked(st)
						break
					}
				}
			}
		}

	case "reminder.triggered":
		rem: protocol.Reminder
		if json.unmarshal(transmute([]byte)evt.payload_json, &rem, allocator = context.temp_allocator) == nil && rem.id != "" {
			if !st.has_me || rem.actor_id == "" || rem.actor_id == st.me.id {
				// #33 Status & Reminders: remove delivered reminder from pending list.
				for existing, idx in st.reminders {
					if existing.id == rem.id {
						ordered_remove(&st.reminders, idx)
						break
					}
				}
				ch_name := ""
				if rem.channel_id != "" {
					for ch in st.channels {
						if ch.id == rem.channel_id {
							ch_name = ch.name
							break
						}
					}
				}
				st.notification_seq += 1
				st.notification_kind = .Reminder
				if ch_name != "" {
					st.notification_title = fmt.aprintf("⏰ Reminder · #%s", ch_name)
				} else {
					st.notification_title = strings.clone("⏰ Reminder")
				}
				st.notification_author_name = ""
				st.notification_body = strings.clone(rem.text)
				st.notification_channel_id = strings.clone(rem.channel_id)
				st.notification_is_dm = false
				st.notification_is_mention = true
				st.notification_is_thread_reply = false
				st.notification_is_jam = false
				bump_version_locked(st)
			}
		}

	case "workspace.emoji_added":
		ce: protocol.Custom_Emoji
		if json.unmarshal(transmute([]byte)evt.payload_json, &ce) == nil && ce.shortcode != "" {
			if ce.shortcode in st.custom_emoji {
				st.custom_emoji[ce.shortcode] = ce
			} else {
				st.custom_emoji[strings.clone(ce.shortcode)] = ce
			}
			bump_version_locked(st)
		}

	case "workspace.emoji_removed":
		Emoji_Rem :: struct {
			id:        string `json:"id"`,
			shortcode: string `json:"shortcode"`,
		}
		p: Emoji_Rem
		if json.unmarshal(transmute([]byte)evt.payload_json, &p, allocator = context.temp_allocator) == nil {
			removed := false
			if p.shortcode != "" {
				if p.shortcode in st.custom_emoji {
					delete_key(&st.custom_emoji, p.shortcode)
					removed = true
				}
			} else if p.id != "" {
				found_key := ""
				for k, v in st.custom_emoji {
					if v.id == p.id {
						found_key = k
						break
					}
				}
				if found_key != "" {
					delete_key(&st.custom_emoji, found_key)
					removed = true
				}
			}
			if removed {
				bump_version_locked(st)
			}
		}

	case "member.joined":
		Member_Joined :: struct {
			channel_id: string         `json:"channel_id"`,
			actor_id:   string         `json:"actor_id"`,
			role:       string         `json:"role"`,
			actor:      protocol.Actor `json:"actor"`,
		}
		p: Member_Joined
		if json.unmarshal(transmute([]byte)evt.payload_json, &p) == nil {
			if p.actor.id != "" {
				found := false
				for &existing in st.actors {
					if existing.id == p.actor.id {
						existing = p.actor
						found = true
						break
					}
				}
				if !found {
					append(&st.actors, p.actor)
				}
			} else if p.actor_id != "" {
				known := false
				for existing in st.actors {
					if existing.id == p.actor_id {
						known = true
						break
					}
				}
				if !known {
					st.pending_actors_refresh = true
				}
			}
			if st.has_me && p.actor_id == st.me.id && p.channel_id != "" {
				has_ch := false
				for ch in st.channels {
					if ch.id == p.channel_id {
						has_ch = true
						break
					}
				}
				if !has_ch {
					st.pending_channels_refresh = true
				}
			}
			bump_version_locked(st)
		}

	case "channel.member_removed":
		Member_Rem :: struct {
			channel_id: string `json:"channel_id"`,
			actor_id:   string `json:"actor_id"`,
		}
		p: Member_Rem
		if json.unmarshal(transmute([]byte)evt.payload_json, &p, allocator = context.temp_allocator) == nil && p.channel_id != "" {
			_ = clear_typer_locked(st, p.channel_id, p.actor_id)
			_ = clear_channel_thread_typers_locked(st, p.channel_id, p.actor_id)
			if st.has_me && p.actor_id == st.me.id {
				for existing, idx in st.channels {
					if existing.id == p.channel_id {
						ordered_remove(&st.channels, idx)
						break
					}
				}
				delete_key(&st.unread_by_channel, p.channel_id)
				delete_key(&st.channel_unread_divider_seq, p.channel_id)
				if old_pins, had_pins := st.pins_by_channel[p.channel_id]; had_pins {
					delete(old_pins)
					delete_key(&st.pins_by_channel, p.channel_id)
				}
				if st.active_channel_id == p.channel_id {
					fallback := ""
					for ch in st.channels {
						if ch.name == "general" {
							fallback = ch.id
							break
						}
					}
					if fallback == "" && len(st.channels) > 0 {
						fallback = st.channels[0].id
					}
					st.active_channel_id = strings.clone(fallback)
				}
			}
			bump_version_locked(st)
		}

	case "reaction.added":
		rx: protocol.Reaction
		if json.unmarshal(transmute([]byte)evt.payload_json, &rx) == nil {
			list, has := st.reactions_by_msg[rx.message_id]
			if !has {
				list = make([dynamic]protocol.Reaction)
			}
			dup := false
			for r in list {
				if r.actor_id == rx.actor_id && r.emoji == rx.emoji {
					dup = true
					break
				}
			}
			if !dup {
				append(&list, rx)
				if !has {
					st.reactions_by_msg[strings.clone(rx.message_id)] = list
				} else {
					st.reactions_by_msg[rx.message_id] = list
				}
				bump_version_locked(st)
			}
		}

	case "reaction.removed":
		rx: protocol.Reaction
		if json.unmarshal(transmute([]byte)evt.payload_json, &rx, allocator = context.temp_allocator) == nil {
			if list, has := st.reactions_by_msg[rx.message_id]; has {
				for r, idx in list {
					if r.actor_id == rx.actor_id && r.emoji == rx.emoji {
						ordered_remove(&list, idx)
						st.reactions_by_msg[rx.message_id] = list
						bump_version_locked(st)
						break
					}
				}
			}
		}

	case "jam.started":
		jam: protocol.Jam
		if json.unmarshal(transmute([]byte)evt.payload_json, &jam) == nil {
			st.active_jam_by_channel[strings.clone(jam.channel_id)] = jam
			is_other := !st.has_me || (jam.started_by != "" && jam.started_by != st.me.id)
			if is_other && st.notif_level_by_channel[jam.channel_id] != "muted" {
				starter := lookup_actor_name_locked(st, jam.started_by) if jam.started_by != "" else "Sync"
				body_txt := jam.title if jam.title != "" else "Started a new Sync"
				st.notification_seq += 1
				st.notification_kind = .Jam_Started
				st.notification_title = strings.clone(starter)
				st.notification_author_name = st.notification_title
				st.notification_body = strings.clone(body_txt)
				st.notification_channel_id = strings.clone(jam.channel_id)
				st.notification_is_dm = channel_is_dm_locked(st, jam.channel_id)
				st.notification_is_mention = false
				st.notification_is_thread_reply = false
				st.notification_is_jam = true
			}
			bump_version_locked(st)
		}

	case "jam.ended":
		jam: protocol.Jam
		if json.unmarshal(transmute([]byte)evt.payload_json, &jam, allocator = context.temp_allocator) == nil {
			delete_key(&st.active_jam_by_channel, jam.channel_id)
			bump_version_locked(st)
		}

	case "jam.transcript":
		tr: protocol.Jam_Transcript
		if json.unmarshal(transmute([]byte)evt.payload_json, &tr, allocator = context.temp_allocator) == nil && tr.jam_id != "" {
			append_jam_transcript_locked(st, tr)
			bump_version_locked(st)
		}

	// #59 Agents: live profile updates, drafts, and proactive suggestions.
	case "agent.profile_updated":
		prof: protocol.Agent_Profile
		if json.unmarshal(transmute([]byte)evt.payload_json, &prof, allocator = context.temp_allocator) == nil && prof.actor_id != "" {
			set_agent_profile_locked(st, prof)
			known := false
			for a in st.actors {
				if a.id == prof.actor_id {
					known = true
					break
				}
			}
			if !known {
				st.pending_actors_refresh = true
			}
			bump_version_locked(st)
		}

	case "agent.draft", "agent.draft_updated":
		draft: protocol.Agent_Draft
		if json.unmarshal(transmute([]byte)evt.payload_json, &draft, allocator = context.temp_allocator) == nil && draft.id != "" && draft.channel_id != "" {
			if upsert_channel_draft_locked(st, draft) {
				bump_version_locked(st)
			}
		}

	case "agent.draft_resolved":
		draft: protocol.Agent_Draft
		if json.unmarshal(transmute([]byte)evt.payload_json, &draft, allocator = context.temp_allocator) == nil && draft.id != "" {
			if remove_channel_draft_locked(st, draft.channel_id, draft.id) {
				bump_version_locked(st)
			}
		}

	case "agent.suggestion":
		sug: protocol.Agent_Suggestion
		if json.unmarshal(transmute([]byte)evt.payload_json, &sug, allocator = context.temp_allocator) == nil && sug.id != "" && sug.channel_id != "" {
			if upsert_channel_suggestion_locked(st, sug) {
				bump_version_locked(st)
			}
		}

	case "agent.suggestion_resolved":
		sug: protocol.Agent_Suggestion
		if json.unmarshal(transmute([]byte)evt.payload_json, &sug, allocator = context.temp_allocator) == nil && sug.id != "" {
			if remove_channel_suggestion_locked(st, sug.channel_id, sug.id) {
				bump_version_locked(st)
			}
		}
	}
}

@(private = "file")
actor_known_locked :: proc(st: ^Client_State, actor_id: string) -> bool {
	for a in st.actors {
		if a.id == actor_id {
			return true
		}
	}
	return false
}

// Asks for a fresh actor list when someone we don't know posts or comes online,
// for example because the event that added them was missed.
@(private = "file")
request_unknown_actor_locked :: proc(st: ^Client_State, actor_id: string) {
	if actor_id != "" && !actor_known_locked(st, actor_id) {
		st.pending_actors_refresh = true
	}
}

// Shown for an actor whose name isn't loaded yet, never the raw ID.
UNKNOWN_ACTOR_NAME :: "Unknown member"

@(private = "file")
lookup_actor_name_locked :: proc(st: ^Client_State, actor_id: string) -> string {
	for a in st.actors {
		if a.id == actor_id {
			return a.display_name if a.display_name != "" else a.handle
		}
	}
	return UNKNOWN_ACTOR_NAME
}

@(private = "file")
channel_is_dm_locked :: proc(st: ^Client_State, channel_id: string) -> bool {
	for ch in st.channels {
		if ch.id == channel_id {
			return ch.kind == "dm" || ch.kind == "group_dm"
		}
	}
	return false
}

@(private = "file")
user_participates_in_thread_locked :: proc(st: ^Client_State, channel_id, root_id: string) -> bool {
	if !st.has_me || root_id == "" {
		return false
	}
	if st.active_thread_root_id == root_id {
		return true
	}
	if clist, chas := st.messages_by_channel[channel_id]; chas {
		for cm in clist {
			if cm.id == root_id {
				if cm.author_id == st.me.id {
					return true
				}
				break
			}
		}
	}
	if tlist, thas := st.thread_messages_by_root[root_id]; thas {
		for tm in tlist {
			if tm.author_id == st.me.id {
				return true
			}
		}
	}
	for ts in st.threads {
		if ts.root.id == root_id {
			return true
		}
	}
	return false
}

@(private = "file")
is_mention_word_char :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '-' || b == '.'
}

@(private = "file")
body_contains_at_token :: proc(lower_body, lower_token: string) -> bool {
	if lower_body == "" || lower_token == "" {
		return false
	}
	needle := fmt.tprintf("@%s", lower_token)
	pos := 0
	for pos <= len(lower_body) - len(needle) {
		idx := strings.index(lower_body[pos:], needle)
		if idx < 0 {
			return false
		}
		abs := pos + idx
		end := abs + len(needle)
		left_ok := abs == 0 || !is_mention_word_char(lower_body[abs - 1])
		right_ok := end >= len(lower_body) || !is_mention_word_char(lower_body[end])
		if left_ok && right_ok {
			return true
		}
		pos = abs + 1
	}
	return false
}

client_body_mentions_actor_or_broadcast :: proc(body, handle: string) -> bool {
	if body == "" || strings.index_byte(body, '@') < 0 {
		return false
	}
	lower_body := strings.to_lower(body, context.temp_allocator)
	lower_handle := strings.to_lower(strings.trim_space(handle), context.temp_allocator)
	return(
		body_contains_at_token(lower_body, lower_handle) ||
		body_contains_at_token(lower_body, "here") ||
		body_contains_at_token(lower_body, "channel")
	)
}

// ============================================================================
// #37 Native Syncs: Live & Loaded Jam Transcript Storage
// ============================================================================

@(private = "file")
clone_jam_transcript :: proc(tr: protocol.Jam_Transcript, allocator := context.allocator) -> protocol.Jam_Transcript {
	out := tr
	if tr.id != "" { out.id = strings.clone(tr.id, allocator) }
	if tr.jam_id != "" { out.jam_id = strings.clone(tr.jam_id, allocator) }
	if tr.workspace_id != "" { out.workspace_id = strings.clone(tr.workspace_id, allocator) }
	if tr.channel_id != "" { out.channel_id = strings.clone(tr.channel_id, allocator) }
	if tr.speaker_actor_id != "" { out.speaker_actor_id = strings.clone(tr.speaker_actor_id, allocator) }
	if tr.speaker_label != "" { out.speaker_label = strings.clone(tr.speaker_label, allocator) }
	if tr.text != "" { out.text = strings.clone(tr.text, allocator) }
	return out
}

@(private = "file")
destroy_jam_transcript :: proc(tr: protocol.Jam_Transcript) {
	if len(tr.id) > 0 { delete(tr.id) }
	if len(tr.jam_id) > 0 { delete(tr.jam_id) }
	if len(tr.workspace_id) > 0 { delete(tr.workspace_id) }
	if len(tr.channel_id) > 0 { delete(tr.channel_id) }
	if len(tr.speaker_actor_id) > 0 { delete(tr.speaker_actor_id) }
	if len(tr.speaker_label) > 0 { delete(tr.speaker_label) }
	if len(tr.text) > 0 { delete(tr.text) }
}

@(private = "file")
append_jam_transcript_locked :: proc(st: ^Client_State, tr: protocol.Jam_Transcript) {
	if tr.jam_id == "" || strings.trim_space(tr.text) == "" {
		return
	}
	if !(tr.jam_id in st.transcripts_by_jam) {
		st.transcripts_by_jam[strings.clone(tr.jam_id)] = make([dynamic]protocol.Jam_Transcript, 0, 16)
	}
	list := &st.transcripts_by_jam[tr.jam_id]
	if tr.id != "" {
		for &existing in list {
			if existing.id == tr.id {
				destroy_jam_transcript(existing)
				existing = clone_jam_transcript(tr)
				return
			}
		}
	}
	append(list, clone_jam_transcript(tr))
	if len(list) > 500 {
		destroy_jam_transcript(list[0])
		ordered_remove(list, 0)
	}
}

state_set_jam_transcripts :: proc(st: ^Client_State, jam_id: string, items: []protocol.Jam_Transcript) {
	if jam_id == "" {
		return
	}
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	if old_list, ok := st.transcripts_by_jam[jam_id]; ok {
		for item in old_list {
			destroy_jam_transcript(item)
		}
		clear(&st.transcripts_by_jam[jam_id])
	} else {
		st.transcripts_by_jam[strings.clone(jam_id)] = make([dynamic]protocol.Jam_Transcript, 0, len(items))
	}
	for item in items {
		append_jam_transcript_locked(st, item)
	}
	bump_version_locked(st)
}

state_append_jam_transcript :: proc(st: ^Client_State, tr: protocol.Jam_Transcript) {
	if tr.jam_id == "" {
		return
	}
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	append_jam_transcript_locked(st, tr)
	bump_version_locked(st)
}

state_list_jam_transcripts :: proc(
	st: ^Client_State,
	jam_id: string,
	allocator := context.temp_allocator,
) -> []protocol.Jam_Transcript {
	if jam_id == "" {
		return nil
	}
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	list, ok := st.transcripts_by_jam[jam_id]
	if !ok || len(list) == 0 {
		return nil
	}
	out := make([]protocol.Jam_Transcript, len(list), allocator)
	for item, i in list {
		out[i] = clone_jam_transcript(item, allocator)
	}
	return out
}

// Marks or clears one person as away. Caller holds st.mu.
set_away_locked :: proc(st: ^Client_State, actor_id: string, away: bool) {
	if actor_id == "" {
		return
	}
	if away {
		if !(actor_id in st.away_actor_ids) {
			st.away_actor_ids[strings.clone(actor_id)] = true
		}
		return
	}
	if actor_id in st.away_actor_ids {
		key, _ := delete_key(&st.away_actor_ids, actor_id)
		delete(key)
	}
}

@(private)
clear_away_locked :: proc(st: ^Client_State) {
	for k in st.away_actor_ids {
		delete(k)
	}
	clear(&st.away_actor_ids)
}

// Whether a person is shown as away: online, but every window of theirs is idle.
actor_is_away_locked :: proc(st: ^Client_State, actor_id: string) -> bool {
	return st.online_actor_ids[actor_id] && st.away_actor_ids[actor_id]
}

// Replaces (or adds) an actor from an actor.updated event or a REST response, and
// keeps st.me's name and profile picture in step. Takes ownership of a's strings.
state_upsert_actor_locked :: proc(st: ^Client_State, a: protocol.Actor) {
	found := false
	for &existing in st.actors {
		if existing.id == a.id {
			existing = a
			found = true
			break
		}
	}
	if !found {
		append(&st.actors, a)
	}
	if st.has_me && st.me.id == a.id {
		st.me.display_name = a.display_name
		st.me.avatar_url = a.avatar_url
	}
	bump_version_locked(st)
}
