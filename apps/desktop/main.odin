package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

// Slack-parity desktop keymap (#178, #246).
AWEN_KEYMAP :: `{"bindings": [
	{"keys": "primary-k",       "action": "dagda.show_palette"},
	{"keys": "primary-shift-k", "action": "dagda.show_palette"},
	{"keys": "primary-g",       "action": "awen.search"},
	{"keys": "primary-shift-f", "action": "awen.search"},
	{"keys": "primary-shift-t", "action": "awen.threads"},
	{"keys": "primary-shift-a", "action": "awen.activity"},
	{"keys": "primary-shift-l", "action": "awen.later"},
	{"keys": "primary-shift-d", "action": "awen.toggle_sidebar"},
	{"keys": "alt-up",          "action": "awen.prev_channel"},
	{"keys": "alt-down",        "action": "awen.next_channel"},
	{"keys": "primary-shift-h", "action": "awen.jam"},
	{"keys": "primary-shift-space", "action": "awen.sync_toggle_mic"},
	{"keys": "primary-e",       "action": "awen.edit_last_message"},
	{"keys": "primary-u",       "action": "awen.upload"},
	{"keys": "primary-1",       "action": "awen.switch_ws_1"},
	{"keys": "primary-2",       "action": "awen.switch_ws_2"},
	{"keys": "primary-3",       "action": "awen.switch_ws_3"},
	{"keys": "primary-4",       "action": "awen.switch_ws_4"},
	{"keys": "primary-5",       "action": "awen.switch_ws_5"},
	{"keys": "primary-6",       "action": "awen.switch_ws_6"},
	{"keys": "primary-7",       "action": "awen.switch_ws_7"},
	{"keys": "primary-8",       "action": "awen.switch_ws_8"},
	{"keys": "primary-9",       "action": "awen.switch_ws_9"},
	{"keys": "alt-1",           "action": "awen.switch_ws_1"},
	{"keys": "alt-2",           "action": "awen.switch_ws_2"},
	{"keys": "alt-3",           "action": "awen.switch_ws_3"},
	{"keys": "alt-4",           "action": "awen.switch_ws_4"},
	{"keys": "alt-5",           "action": "awen.switch_ws_5"},
	{"keys": "alt-6",           "action": "awen.switch_ws_6"},
	{"keys": "alt-7",           "action": "awen.switch_ws_7"},
	{"keys": "alt-8",           "action": "awen.switch_ws_8"},
	{"keys": "alt-9",           "action": "awen.switch_ws_9"},
	{"keys": "escape",          "context": "composer", "action": "awen.cancel_edit"},
	{"keys": "escape",          "action": "awen.cancel_edit"},
	{"keys": "primary-b",       "context": "composer", "action": "awen.fmt_bold"},
	{"keys": "primary-i",       "context": "composer", "action": "awen.fmt_italic"},
	{"keys": "primary-shift-x", "context": "composer", "action": "awen.fmt_strike"},
	{"keys": "primary-shift-c", "context": "composer", "action": "awen.fmt_code"},
	{"keys": "enter",           "context": "composer", "action": "awen.send_message"},
	{"keys": "primary-enter",   "context": "composer", "action": "awen.send_message", "arg": "force"},
	{"keys": "enter",           "context": "thread_composer", "action": "awen.send_thread_reply"},
	{"keys": "primary-enter",   "context": "thread_composer", "action": "awen.send_thread_reply", "arg": "force"},
	{"keys": "alt-shift-up",    "action": "awen.prev_unread_channel"},
	{"keys": "alt-shift-down",  "action": "awen.next_unread_channel"},
	{"keys": "shift-escape",    "action": "awen.mark_all_read"},
	{"keys": "primary-comma",   "action": "awen.preferences"}
]}`

@(private = "file")
copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	copy(dst[:n], src[:n])
	return string(dst[:n])
}

// Tray icons: the official Awen mark (assets/brand/awen-icon.svg) rendered at
// 32x32 by tray/README.md, plus a copy with the unread badge.
TRAY_ICON_PNG        :: #load("tray/awen-tray-32.png")
TRAY_UNREAD_ICON_PNG :: #load("tray/awen-tray-unread-32.png")

// Preferences Modal: package-visible so preferences.odin can apply Dark/Light/System immediately.
apply_scheme :: proc(app: ^Desktop_App, scheme: controls.Scheme) {
	app.theme = scheme == .Dark ? awen_dark_theme() : awen_light_theme()
	app.tokens = controls.tokens(scheme)
	app.palette = controls.palette_of(app.tokens)
	app.palette.field_selection = dagda.Color{79, 70, 229, 255}
	// #40 Unified Composer: keep seamless composer field colors synced with active theme
	sync_composer_field_colors(app)
}

@(private = "file")
active_channel_id :: proc(app: ^Desktop_App) -> string {
	sync.mutex_lock(&app.client_state.mu)
	defer sync.mutex_unlock(&app.client_state.mu)
	return app.client_state.active_channel_id
}

@(private = "file")
is_signed_in :: proc(app: ^Desktop_App) -> bool {
	sync.mutex_lock(&app.job_mu)
	defer sync.mutex_unlock(&app.job_mu)
	return app.signed_in
}

// Hover Pill: package-visible so msg_hover_pill.odin can trigger inline editing cleanly.
start_editing_message :: proc(app: ^Desktop_App, msg_id, channel_id, body: string) -> bool {
	if msg_id == "" {
		return false
	}
	app.editing_msg_id = copy_into(app.editing_msg_buf[:], msg_id)
	app.editing_channel_id = copy_into(app.editing_channel_buf[:], channel_id)
	app.composer_text = copy_into(app.composer_buf[:], body)
	app.composer_caret = len(app.composer_text)
	app.composer_anchor = app.composer_caret
	app.composer_dismiss = -1
	_ = sdlhost.request_text_selection(ID_COMPOSER_FIELD, len(app.composer_text), len(app.composer_text))
	return true
}

// Hover Pill: package-visible so msg_hover_pill.odin can cancel inline editing on delete.
cancel_editing_message :: proc(app: ^Desktop_App, focus_composer := true) -> bool {
	if app.editing_msg_id == "" {
		return false
	}
	app.editing_msg_id = ""
	app.editing_channel_id = ""
	// #34 Search, Schedule, Forward & Drafts: restore any saved draft after canceling edit
	restored := get_channel_draft(app, active_channel_id(app))
	app.composer_text = copy_into(app.composer_buf[:], restored)
	app.composer_caret = len(app.composer_text)
	app.composer_anchor = app.composer_caret
	app.composer_dismiss = -1
	if focus_composer {
		_ = sdlhost.request_text_selection(ID_COMPOSER_FIELD, app.composer_caret, app.composer_caret)
	}
	return true
}

@(private = "file")
edit_last_own_message :: proc(app: ^Desktop_App) -> bool {
	if !is_signed_in(app) || app.editing_msg_id != "" || len(strings.trim_space(app.composer_text)) > 0 {
		return false
	}
	mid := ""
	mcid := ""
	mbody := ""
	sync.mutex_lock(&app.client_state.mu)
	if app.client_state.has_me && app.client_state.me.id != "" {
		my_id := app.client_state.me.id
		cid := app.client_state.active_channel_id
		if cid == "" && len(app.client_state.channels) > 0 {
			cid = app.client_state.channels[0].id
		}
		if msgs, ok := app.client_state.messages_by_channel[cid]; ok {
			for i := len(msgs) - 1; i >= 0; i -= 1 {
				m := msgs[i]
				if m.author_id == my_id && m.deleted_at == 0 {
					mid = strings.clone(m.id, context.temp_allocator)
					mcid = strings.clone(m.channel_id, context.temp_allocator)
					mbody = strings.clone(m.body, context.temp_allocator)
					break
				}
			}
		}
	}
	sync.mutex_unlock(&app.client_state.mu)
	if mid == "" {
		return false
	}
	return start_editing_message(app, mid, mcid, mbody)
}

@(private = "file")
submit_composer :: proc(app: ^Desktop_App) -> bool {
	text := strings.trim_space(app.composer_text)

	// Inline edit mode: save edited message instead of posting a new one.
	if app.editing_msg_id != "" {
		if len(text) == 0 {
			return false
		}
		mid := strings.clone(app.editing_msg_id, context.temp_allocator)
		cid := app.editing_channel_id != "" ? strings.clone(app.editing_channel_id, context.temp_allocator) : active_channel_id(app)
		now_ts := protocol.now_unix()
		sync.mutex_lock(&app.client_state.mu)
		if list, has := app.client_state.messages_by_channel[cid]; has {
			for &m in list {
				if m.id == mid {
					m.body = strings.clone(text)
					m.edited_at = now_ts
					break
				}
			}
		}
		for _, tlist in app.client_state.thread_messages_by_root {
			for &tm in tlist {
				if tm.id == mid {
					tm.body = strings.clone(text)
					tm.edited_at = now_ts
					break
				}
			}
		}
		sync.mutex_unlock(&app.client_state.mu)
		sdlhost.scroll_invalidate_all(ID_SCROLL_TIMELINE)
		enqueue_job(app, {kind = .Edit_Message, str1 = cid, str2 = mid, str3 = text})
		app.editing_msg_id = ""
		app.editing_channel_id = ""
		// #34 Search, Schedule, Forward & Drafts: restore any saved draft after finishing edit
		restored := get_channel_draft(app, cid)
		app.composer_text = copy_into(app.composer_buf[:], restored)
		app.composer_caret = len(app.composer_text)
		app.composer_anchor = app.composer_caret
		app.composer_dismiss = -1
		return true
	}

	cid := active_channel_id(app)
	has_pending := cid != "" && pending_attachments_count_for_channel(app, cid) > 0
	if len(text) == 0 && !has_pending {
		return false
	}

	if len(text) == 0 || !dispatch_slash_command(app, cid, text) {
		if cid == "" {
			return false
		}
		att_ids, att_count := take_pending_attachment_ids(app, cid)
		enqueue_job(app, {kind = .Send_Message, str1 = cid, str2 = text, att_ids = att_ids, att_count = att_count})
	}

	if cid != "" {
		client.state_clear_unread_divider(&app.client_state, cid)
		// #34 Search, Schedule, Forward & Drafts: clear channel draft on send
		set_channel_draft(app, cid, "")
	}
	app.last_typing_sent_ok = false
	app.composer_text = copy_into(app.composer_buf[:], "")
	app.composer_caret = 0
	app.composer_anchor = 0
	app.composer_dismiss = -1
	return true
}

@(private = "file")
submit_thread_reply :: proc(app: ^Desktop_App) -> bool {
	sync.mutex_lock(&app.client_state.mu)
	cid := app.client_state.active_channel_id
	root_id := app.client_state.active_thread_root_id
	_, is_ext := active_thread_external_meta_locked(app)
	sync.mutex_unlock(&app.client_state.mu)
	if cid == "" || root_id == "" {
		return false
	}
	text, send_internal := resolve_thread_internal_send(app.thread_text, is_ext, app.ext_ui.thread_internal_mode)
	if len(text) == 0 {
		return false
	}
	enqueue_job(app, {
		kind  = .Send_Thread_Reply,
		str1  = cid,
		str2  = root_id,
		str3  = text,
		flag  = false if send_internal else app.thread_broadcast,
		flag2 = send_internal,
	})
	// #34 Search, Schedule, Forward & Drafts: clear thread draft on send
	set_thread_draft(app, root_id, "")
	app.last_thread_typing_sent_ok = false
	app.thread_text = copy_into(app.thread_buf[:], "")
	app.thread_broadcast = false
	return true
}

@(private = "file")
step_channel :: proc(app: ^Desktop_App, delta: int) -> bool {
	next_id := ""
	sync.mutex_lock(&app.client_state.mu)
	n := len(app.client_state.channels)
	if n > 0 {
		cur := 0
		for ch, i in app.client_state.channels {
			if ch.id == app.client_state.active_channel_id {
				cur = i
				break
			}
		}
		target := (cur + delta + n) % n
		next_id = strings.clone(app.client_state.channels[target].id, context.temp_allocator)
	}
	sync.mutex_unlock(&app.client_state.mu)
	if next_id != "" {
		_ = cancel_editing_message(app, focus_composer = false)
		// #43/#44 Sidebar & Polish
		mark_channel_loading_if_uncached(app, next_id)
		enqueue_job(app, {kind = .Select_Channel, str1 = next_id})
		return true
	}
	return false
}

@(private = "file")
toggle_message_reaction :: proc(app: ^Desktop_App, msg_id, emoji: string) {
	if msg_id == "" || emoji == "" {
		return
	}
	sync.mutex_lock(&app.client_state.mu)
	my_id := app.client_state.me.id
	has_mine := false
	if rlist, ok := app.client_state.reactions_by_msg[msg_id]; ok {
		for r in rlist {
			if r.actor_id == my_id && r.emoji == emoji {
				has_mine = true
				break
			}
		}
	}
	sync.mutex_unlock(&app.client_state.mu)
	enqueue_job(app, {kind = .Toggle_Reaction, str1 = msg_id, str2 = emoji, flag = !has_mine})
}

on_handle :: proc(ud: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	note_user_activity((^Desktop_App)(ud))
	if action != .Activate {
		return false
	}
	app := (^Desktop_App)(ud)
	if handle_sidebar_teammate_click(app, id) {
		return true
	}

	// Preferences Modal: handle modal controls & triggers first so overlay clicks never leak.
	if handle_preferences_click(app, id) {
		return true
	}
	// #41/#42 Header & Responsive: sidebar toggle, narrow overflow button, overlay drawer scrim.
	if handle_header_responsive_click(app, id) {
		return true
	}
	// Auto-Updater: update banner buttons & "Check for Updates…" menu item.
	if handle_updater_click(app, id) {
		return true
	}

	switch id {
	case ID_SIGNIN_REVEAL_BTN:
		app.token_revealed = !app.token_revealed
		return true
	case ID_SIGNIN_SSO_BTN:
		app.signed_out_notice = false
		srv := strings.trim_space(app.server_url)
		if srv == "" {
			srv = "https://chat.visioffice.app"
		}
		start_browser_sso(app, srv)
		return true
	case ID_SIGNIN_CONNECT:
		srv := strings.trim_space(app.server_url)
		tok := strings.trim_space(app.token_input)
		if srv == "" || tok == "" {
			set_status_banner(app, "Enter both Server URL and token (or click Sign in via Browser)")
			return true
		}
		enqueue_job(app, {kind = .Connect_Token, str1 = srv, str2 = tok, str3 = app.initial_ws_id, flag = true})
		return true

	// #43/#44 Sidebar & Polish
	case ID_WS_DROPDOWN_BTN, ID_WS_TITLE, ID_SIDE_WS_TITLE_LBL, ID_WS_STATUS, ID_WS_STATUS_DOT, ID_WS_CHEVRON_ICON, ID_WS_MARK_BG, ID_WS_MARK_TXT:
		app.ws_picker_open = !app.ws_picker_open
		if app.ws_picker_open {
			app.emoji_picker_open = false
			app.emoji_picker_msg_id = ""
			// #32 Channel Details
			app.ch_det.notif_menu_open = false
			// Hover Pill
			close_msg_popovers(app)
		}
		return true

	case ID_WS_SWITCH_BTN:
		next_ws := ""
		sync.mutex_lock(&app.client_state.mu)
		n := len(app.client_state.workspaces)
		if n > 1 {
			cur := 0
			for w, i in app.client_state.workspaces {
				if w.id == app.client_state.active_workspace_id {
					cur = i
					break
				}
			}
			next_ws = strings.clone(app.client_state.workspaces[(cur + 1) % n].id, context.temp_allocator)
		}
		sync.mutex_unlock(&app.client_state.mu)
		if next_ws != "" {
			_ = cancel_editing_message(app, focus_composer = false)
			enqueue_job(app, {kind = .Switch_Workspace, str1 = next_ws})
		}
		return true

	case ID_NAV_THREADS, ID_NAV_ICON_THREADS, ID_MENU_THREADS:
		app.right_panel = app.right_panel == .Threads ? .None : .Threads
		if app.right_panel == .Threads {
			enqueue_job(app, {kind = .Load_Threads_List})
		}
		return true
	case ID_NAV_ACTIVITY, ID_NAV_ICON_ACTIVITY, ID_MENU_ACTIVITY:
		app.right_panel = app.right_panel == .Activity ? .None : .Activity
		if app.right_panel == .Activity {
			enqueue_job(app, {kind = .Load_Activity_List})
		}
		return true
	case ID_NAV_LATER, ID_NAV_ICON_LATER, ID_MENU_LATER:
		app.right_panel = app.right_panel == .Later ? .None : .Later
		if app.right_panel == .Later {
			enqueue_job(app, {kind = .Load_Bookmarks_List})
		}
		return true
	case ID_NAV_AGENTS, ID_NAV_ICON_AGENTS:
		if app.right_panel == .Admin && app.admin_tab == .Agents {
			app.right_panel = .None
		} else {
			open_admin_panel(app, .Agents)
		}
		return true
	// #33 Status & Reminders
	case ID_ME_PILL_BG, ID_ME_AVATAR_BG, ID_ME_AVATAR_TXT, ID_ME_DOT, ID_ME_NAME, ID_ME_STATUS:
		if app.right_panel == .Status {
			app.right_panel = .None
		} else {
			open_status_panel(app)
		}
		return true
	case ID_NAV_REMINDERS, ID_NAV_ICON_REMINDERS:
		if app.right_panel == .Reminders {
			app.right_panel = .None
		} else {
			open_reminders_panel(app)
		}
		return true
	case ID_BTN_NEW_CH:
		if app.right_panel == .New_Channel {
			app.right_panel = .None
		} else {
			open_new_channel_panel(app)
		}
		return true
	case ID_BTN_NEW_DM:
		if app.right_panel == .New_DM {
			app.right_panel = .None
		} else {
			open_new_dm_panel(app)
		}
		return true

	case ID_ADMIN_TAB_AGENTS:
		app.admin_tab = .Agents
		return true
	case ID_ADMIN_TAB_SETTINGS:
		app.admin_tab = .Settings
		sync_ws_rename_field(app, force = true)
		return true
	case ID_AGENT_TOK_COPY:
		sync.mutex_lock(&app.job_mu)
		tok := strings.clone(app.minted_agent_token, context.temp_allocator)
		sync.mutex_unlock(&app.job_mu)
		if tok != "" && set_clipboard_text(tok) {
			sync.mutex_lock(&app.job_mu)
			app.minted_token_copied = true
			sync.mutex_unlock(&app.job_mu)
			set_status_banner(app, "Agent MCP token copied to clipboard")
		} else {
			set_status_banner(app, "Failed to copy token to clipboard")
		}
		return true
	case ID_AGENT_TOK_DISMISS:
		clear_minted_agent_token(app)
		return true
	case ID_AGENT_SPAWN_BTN:
		_ = submit_spawn_agent(app)
		return true
	case ID_WS_NAME_SAVE_BTN:
		return submit_rename_workspace(app)
	case ID_SETTINGS_INVITE_BTN:
		open_people_and_invites(app, allow_cloud_fallback = true)
		return true
	case ID_NEW_CH_PUB_BTN:
		app.new_ch_private = false
		return true
	case ID_NEW_CH_PRIV_BTN:
		app.new_ch_private = true
		return true
	case ID_NEW_CH_CANCEL_BTN:
		app.right_panel = .None
		return true
	case ID_NEW_CH_SUBMIT_BTN:
		return submit_create_channel(app)
	case ID_NEW_DM_CLEAR_BTN:
		new_dm_clear_selected(app)
		return true
	case ID_NEW_DM_START_BTN:
		return submit_start_dm(app)

	case ID_BTN_STAR:
		cid := active_channel_id(app)
		if cid != "" {
			sync.mutex_lock(&app.client_state.mu)
			was_starred := app.client_state.starred_channel_ids[cid]
			sync.mutex_unlock(&app.client_state.mu)
			enqueue_job(app, {kind = .Toggle_Star, str1 = cid, flag = !was_starred})
		}
		return true
	case ID_BTN_PINS:
		app.right_panel = app.right_panel == .Pins ? .None : .Pins
		return true
	case ID_BTN_SEARCH, ID_MENU_SEARCH, ID_MENU_EDIT_FIND:
		app.right_panel = app.right_panel == .Search ? .None : .Search
		return true
	case ID_BTN_JAM:
		if cid := active_channel_id(app); cid != "" {
			if app.sync_session.active && sync_str(app.sync_session.channel_id_buf[:], app.sync_session.channel_id_len) == cid {
				app.right_panel = app.right_panel == .Sync ? .None : .Sync
			} else {
				enqueue_job(app, {kind = .Start_Jam, str1 = cid})
			}
		}
		return true
	case ID_BTN_LOAD_OLDER:
		if cid := active_channel_id(app); cid != "" {
			enqueue_job(app, {kind = .Load_Older, str1 = cid})
		}
		return true
	case ID_BTN_NEW_MSGS:
		app.unread_below = 0
		_ = sdlhost.scroll_pin_to_bottom(ID_SCROLL_TIMELINE)
		return true

	case ID_COMPOSER_ATTACH, ID_COMPOSER_ATTACH_ICON:
		return open_upload_file_dialog(app)
	case ID_COMPOSER_SEND:
		if submit_composer(app) {
			_ = sdlhost.request_text_selection(ID_COMPOSER_FIELD, 0, 0)
			return true
		}
		return false
	case ID_EDIT_CANCEL_BTN:
		return cancel_editing_message(app)
	case ID_RIGHT_CLOSE:
		app.right_panel = .None
		return true
	case ID_SEARCH_GO:
		q := strings.trim_space(app.search_text)
		if q != "" {
			enqueue_job(app, {kind = .Run_Search, str1 = q})
		}
		return true
	case ID_THREAD_BROADCAST:
		app.thread_broadcast = !app.thread_broadcast
		return true
	case ID_THREAD_SEND:
		return submit_thread_reply(app)

	case ID_MENU_TOGGLE_SIDE:
		// #41/#42 Header & Responsive
		toggle_sidebar_responsive(app)
		return true
	case ID_MENU_MUTE:
		app.muted_global = !app.muted_global
		// Preferences Modal: keep mute toggle in sync & persist
		app.prefs.data.mute_all_notifs = app.muted_global
		_ = save_preferences_to_disk(app)
		return true
	case ID_MENU_SIGNOUT:
		_ = cancel_editing_message(app, focus_composer = false)
		enqueue_job(app, {kind = .Sign_Out})
		return true
	case ID_MENU_ACCOUNT:
		open_account_settings(app)
		return true
	case ID_MENU_OPEN:
		_ = sdlhost.show_window()
		return true
	case ID_MENU_QUIT:
		sdlhost.quit_app()
		return true
	}

	if handle_external_thread_click(app, id) {
		return true
	}

	// #34 Search, Schedule, Forward & Drafts: search chips, scheduled panel, forward panel
	if handle_search_chip_click(app, id) {
		return true
	}
	if handle_scheduled_panel_click(app, id) {
		return true
	}
	if handle_forward_panel_click(app, id) {
		return true
	}

	// Entity / Workspace Rail buttons.
	if id >= ID_RAIL_WS_BASE && id < ID_RAIL_WS_BASE + dagda.Object_Id(app.rail_ws_count) {
		slot := int(id - ID_RAIL_WS_BASE)
		wid := app.rail_ws_ids[slot]
		if wid != "" {
			app.ws_picker_open = false
			_ = cancel_editing_message(app, focus_composer = false)
			enqueue_job(app, {kind = .Switch_Workspace, str1 = wid})
			return true
		}
	}

	// #43/#44 Sidebar & Polish: collapsible sections, AI Agents rows & "+" button
	if handle_sidebar_polish_click(app, id) {
		return true
	}

	// Sidebar channel buttons (plus decorative overlays: lock icon, DM avatar/dot, unread badge).
	sidebar_slot := -1
	if id >= ID_SIDEBAR_CH_BASE && id < ID_SIDEBAR_CH_BASE + dagda.Object_Id(app.sidebar_ch_count) {
		sidebar_slot = int(id - ID_SIDEBAR_CH_BASE)
	} else if id >= ID_SIDEBAR_LOCK_BASE && id < ID_SIDEBAR_LOCK_BASE + dagda.Object_Id(app.sidebar_ch_count) {
		sidebar_slot = int(id - ID_SIDEBAR_LOCK_BASE)
	} else if id >= ID_SIDEBAR_AV_BG_BASE && id < ID_SIDEBAR_AV_BG_BASE + dagda.Object_Id(app.sidebar_ch_count) {
		sidebar_slot = int(id - ID_SIDEBAR_AV_BG_BASE)
	} else if id >= ID_SIDEBAR_AV_TXT_BASE && id < ID_SIDEBAR_AV_TXT_BASE + dagda.Object_Id(app.sidebar_ch_count) {
		sidebar_slot = int(id - ID_SIDEBAR_AV_TXT_BASE)
	} else if id >= ID_SIDEBAR_DOT_BASE && id < ID_SIDEBAR_DOT_BASE + dagda.Object_Id(app.sidebar_ch_count) {
		sidebar_slot = int(id - ID_SIDEBAR_DOT_BASE)
	} else if id >= ID_SIDEBAR_UNREAD_BASE && id < ID_SIDEBAR_UNREAD_BASE + dagda.Object_Id(app.sidebar_ch_count * 2) {
		sidebar_slot = int((id - ID_SIDEBAR_UNREAD_BASE) / 2)
	}
	if sidebar_slot >= 0 && sidebar_slot < app.sidebar_ch_count {
		cid := app.sidebar_ch_ids[sidebar_slot]
		if cid != "" {
			_ = cancel_editing_message(app, focus_composer = false)
			// #43/#44 Sidebar & Polish
			mark_channel_loading_if_uncached(app, cid)
			enqueue_job(app, {kind = .Select_Channel, str1 = cid})
			return true
		}
	}

	// Right-panel Admin agent actions (DM & Revoke) and New DM participant rows.
	if id >= ID_ADMIN_AGENT_DM_BASE && id < ID_ADMIN_AGENT_DM_BASE + dagda.Object_Id(app.admin_agent_count) {
		idx := int(id - ID_ADMIN_AGENT_DM_BASE)
		aid := app.admin_agent_ids[idx]
		if aid != "" {
			_ = cancel_editing_message(app, focus_composer = false)
			app.right_panel = .None
			enqueue_job(app, {kind = .Create_DM, str1 = aid})
			return true
		}
	}
	if id >= ID_ADMIN_AGENT_REVOKE_BASE && id < ID_ADMIN_AGENT_REVOKE_BASE + dagda.Object_Id(app.admin_agent_count) {
		idx := int(id - ID_ADMIN_AGENT_REVOKE_BASE)
		aid := app.admin_agent_ids[idx]
		hdl := app.admin_agent_handles[idx]
		if aid != "" {
			enqueue_job(app, {kind = .Revoke_Actor, str1 = aid, str2 = hdl})
			return true
		}
	}
	if id >= ID_NEW_DM_ROW_BASE && id < ID_NEW_DM_ROW_BASE + dagda.Object_Id(app.new_dm_row_count) {
		idx := int(id - ID_NEW_DM_ROW_BASE)
		aid := app.new_dm_row_actor_ids[idx]
		if aid != "" {
			_ = new_dm_toggle_selected(app, aid)
			return true
		}
	}

	// Right-panel clickable rows (Search hits, Pins, Threads, Activity, Later).
	if id >= ID_RIGHT_ITEM_BASE && id < ID_RIGHT_ITEM_BASE + dagda.Object_Id(app.right_item_count) {
		idx := int(id - ID_RIGHT_ITEM_BASE)
		ch_id := app.right_item_ch[idx]
		msg_id := app.right_item_msg[idx]
		if ch_id != "" {
			_ = cancel_editing_message(app, focus_composer = false)
			enqueue_job(app, {kind = .Select_Channel, str1 = ch_id})
			if app.right_panel == .Threads && msg_id != "" {
				app.right_panel = .Thread
				enqueue_job(app, {kind = .Load_Thread, str1 = ch_id, str2 = msg_id})
			}
			return true
		}
	}

	// Inline clickable links, @mentions, #channels (#342).
	for i in 0 ..< app.inline_target_n {
		tgt := app.inline_targets[i]
		if tgt.action_id == id {
			switch tgt.kind {
			case .Url:
				open_external_url(tgt.value)
				set_status_banner(app, "Opened %s", tgt.value)
			case .Mention:
				enqueue_job(app, {kind = .Open_DM_By_Handle, str1 = tgt.value})
			case .Channel:
				target_cid := ""
				q := strings.to_lower(tgt.value, context.temp_allocator)
				sync.mutex_lock(&app.client_state.mu)
				for ch in app.client_state.channels {
					if strings.to_lower(ch.name, context.temp_allocator) == q {
						target_cid = strings.clone(ch.id, context.temp_allocator)
						break
					}
				}
				sync.mutex_unlock(&app.client_state.mu)
				if target_cid != "" {
					_ = cancel_editing_message(app, focus_composer = false)
					enqueue_job(app, {kind = .Select_Channel, str1 = target_cid})
				}
			}
			return true
		}
	}

	// Hover Pill: floating icon actions, author avatar/name profile card, and profile card buttons.
	if handle_msg_hover_pill_click(app, id) {
		return true
	}

	// Clickable reaction pills and thread reply pill in message footers.
	for i in 0 ..< MAX_VISIBLE_MSGS {
		rb := &app.row_bufs[i]
		if rb.msg_id == "" {
			continue
		}
		if rb.thread_btn_id != 0 && id == rb.thread_btn_id {
			app.right_panel = .Thread
			enqueue_job(app, {kind = .Load_Thread, str1 = rb.channel_id, str2 = rb.msg_id})
			return true
		}
		for k in 0 ..< rb.rx_pill_count {
			pill := &rb.rx_pills[k]
			if id == pill.btn_id && pill.emoji_len > 0 {
				emoji := string(pill.emoji_buf[:pill.emoji_len])
				toggle_message_reaction(app, rb.msg_id, emoji)
				return true
			}
		}
	}

	// #40 Unified Composer: @ mention & 😊 emoji toolbar buttons
	if handle_unified_composer_click(app, id) {
		return true
	}

	// #35 Formatting, Block Markdown & Hotkeys
	if handle_fmt_button_click(app, id) {
		return true
	}

	if handle_attachment_click(app, id) {
		return true
	}
	// #36 Admin Tabs & Custom Emoji
	if handle_admin_ext_click(app, id) {
		return true
	}

	// #32 Channel Details
	if handle_channel_details_click(app, id) {
		return true
	}

	// #33 Status & Reminders
	if handle_avatar_click(app, id) {
		return true
	}
	if handle_status_reminders_click(app, id) {
		return true
	}

	// #59 Agents: draft cards, suggestion cards, spawn, profile, settings & automations
	if handle_agent_panels_click(app, id) {
		return true
	}

	// #37 Native LiveKit Syncs
	if handle_sync_click(app, id) {
		return true
	}

	return false
}

on_action :: proc(ud: rawptr, inv: sdlhost.Action_Invocation) -> bool {
	app := (^Desktop_App)(ud)
	switch inv.name {
	case "awen.search":
		app.right_panel = app.right_panel == .Search ? .None : .Search
		return true
	case "awen.threads":
		app.right_panel = app.right_panel == .Threads ? .None : .Threads
		if app.right_panel == .Threads { enqueue_job(app, {kind = .Load_Threads_List}) }
		return true
	case "awen.activity":
		app.right_panel = app.right_panel == .Activity ? .None : .Activity
		if app.right_panel == .Activity { enqueue_job(app, {kind = .Load_Activity_List}) }
		return true
	case "awen.later":
		app.right_panel = app.right_panel == .Later ? .None : .Later
		if app.right_panel == .Later { enqueue_job(app, {kind = .Load_Bookmarks_List}) }
		return true
	// #34 Search, Schedule, Forward & Drafts
	case "awen.scheduled":
		if app.right_panel == .Scheduled {
			app.right_panel = .None
		} else {
			open_scheduled_panel(app)
		}
		return true
	case "awen.admin":
		if app.right_panel == .Admin {
			app.right_panel = .None
		} else {
			open_admin_panel(app, .Agents)
		}
		return true
	case "awen.new_channel":
		open_new_channel_panel(app)
		return true
	case "awen.new_dm":
		open_new_dm_panel(app)
		return true
	case "awen.invite_people":
		open_people_and_invites(app)
		return true
	// #36 Admin Tabs & Custom Emoji
	case "awen.archived_channels":
		open_admin_panel(app, .Archived)
		return true
	case "awen.audit_log":
		open_admin_panel(app, .Audit)
		return true
	case "awen.custom_emoji":
		open_admin_panel(app, .Emoji)
		return true
	// #32 Channel Details
	case "awen.channel_details":
		toggle_channel_details_panel(app)
		return true
	// #33 Status & Reminders
	case "awen.status_picker":
		if app.right_panel == .Status {
			app.right_panel = .None
		} else {
			open_status_panel(app)
		}
		return true
	case "awen.reminders":
		if app.right_panel == .Reminders {
			app.right_panel = .None
		} else {
			open_reminders_panel(app)
		}
		return true
	case "awen.toggle_sidebar":
		// #41/#42 Header & Responsive
		toggle_sidebar_responsive(app)
		return true
	case "awen.toggle_menubar":
		app.menus_hidden = !app.menus_hidden
		// Preferences Modal: keep menu bar toggle in sync & persist
		app.prefs.data.show_menu_bar = !app.menus_hidden
		_ = save_preferences_to_disk(app)
		return true
	// Preferences Modal
	case "awen.preferences":
		toggle_preferences_modal(app)
		return true
	// Auto-Updater
	case "awen.check_updates":
		_ = updater_manual_check(app)
		return true
	case "awen.prev_channel":
		return step_channel(app, -1)
	case "awen.next_channel":
		return step_channel(app, 1)
	case "awen.jam":
		if cid := active_channel_id(app); cid != "" {
			if app.sync_session.active && sync_str(app.sync_session.channel_id_buf[:], app.sync_session.channel_id_len) == cid {
				app.right_panel = app.right_panel == .Sync ? .None : .Sync
			} else {
				enqueue_job(app, {kind = .Start_Jam, str1 = cid})
			}
		}
		return true
	case "awen.sync_toggle_mic":
		if sync_media_toggle_mic(app) {
			set_status_banner(app, "Sync microphone %s", "unmuted" if app.sync_session.mic_on else "muted")
			return true
		}
		return false
	case "awen.sync_panel":
		if app.sync_session.active {
			app.right_panel = app.right_panel == .Sync ? .None : .Sync
			return true
		}
		return false
	case "awen.sync_leave":
		if app.sync_session.active {
			sync_media_leave(app)
			if app.right_panel == .Sync {
				app.right_panel = .None
			}
			set_status_banner(app, "Left Sync")
			return true
		}
		return false
	case "awen.upload":
		return open_upload_file_dialog(app)
	case "awen.open_channel":
		if inv.arg != "" {
			_ = cancel_editing_message(app, focus_composer = false)
			enqueue_job(app, {kind = .Select_Channel, str1 = inv.arg})
			return true
		}
	case "awen.open_dm":
		if inv.arg != "" {
			_ = cancel_editing_message(app, focus_composer = false)
			enqueue_job(app, {kind = .Open_DM_By_Handle, str1 = inv.arg})
			return true
		}
	case "awen.sign_out":
		_ = cancel_editing_message(app, focus_composer = false)
		enqueue_job(app, {kind = .Sign_Out})
		return true
	case "awen.account_settings":
		open_account_settings(app)
		return true
	case "awen.edit_last_message":
		return edit_last_own_message(app)
	case "awen.cancel_edit":
		// Preferences Modal: Esc closes modal first, then header overflow, then cancels edit, then overlay drawer, else marks read.
		if app.prefs.open {
			close_preferences_modal(app)
			return true
		}
		// #41/#42 Header & Responsive
		if app.hdr.overflow_open {
			app.hdr.overflow_open = false
			return true
		}
		if cancel_editing_message(app) {
			return true
		}
		if app.agents.editing_draft_id != "" {
			app.agents.editing_draft_id = ""
			app.agents.editing_draft_in_thread = false
			app.agents.draft_edit_text = ""
			return true
		}
		if app.agents.settings_confirm_rev {
			app.agents.settings_confirm_rev = false
			return true
		}
		if app.agents.auto_form_open {
			app.agents.auto_form_open = false
			app.agents.auto_edit_id = ""
			return true
		}
		if app.hdr.right_is_overlay && app.right_panel != .None {
			app.right_panel = .None
			return true
		}
		return mark_active_channel_read(app)
	case "awen.switch_ws_1": return switch_workspace_by_index(app, 0)
	case "awen.switch_ws_2": return switch_workspace_by_index(app, 1)
	case "awen.switch_ws_3": return switch_workspace_by_index(app, 2)
	case "awen.switch_ws_4": return switch_workspace_by_index(app, 3)
	case "awen.switch_ws_5": return switch_workspace_by_index(app, 4)
	case "awen.switch_ws_6": return switch_workspace_by_index(app, 5)
	case "awen.switch_ws_7": return switch_workspace_by_index(app, 6)
	case "awen.switch_ws_8": return switch_workspace_by_index(app, 7)
	case "awen.switch_ws_9": return switch_workspace_by_index(app, 8)
	// #35 Formatting, Block Markdown & Hotkeys
	case "awen.fmt_bold":
		return apply_composer_format(app, .Bold)
	case "awen.fmt_italic":
		return apply_composer_format(app, .Italic)
	case "awen.fmt_strike":
		return apply_composer_format(app, .Strike)
	case "awen.fmt_code":
		return apply_composer_format(app, .Code)
	case "awen.fmt_quote":
		return apply_composer_format(app, .Quote)
	case "awen.fmt_bullet":
		return apply_composer_format(app, .Bullet)
	case "awen.send_message":
		// Preferences Modal: honor "Enter sends message" (Ctrl/Cmd+Enter passes arg="force").
		if inv.arg != "force" && !prefs_enter_sends(app) {
			return insert_composer_newline(app)
		}
		if app.ac_count == 0 && submit_composer(app) {
			_ = sdlhost.request_text_selection(ID_COMPOSER_FIELD, 0, 0)
			return true
		}
		return false
	case "awen.send_thread_reply":
		if inv.arg != "force" && !prefs_enter_sends(app) {
			return insert_thread_newline(app)
		}
		if submit_thread_reply(app) {
			_ = sdlhost.request_text_selection(ID_THREAD_FIELD, 0, 0)
			return true
		}
		return false
	case "awen.prev_unread_channel":
		return step_unread_channel(app, -1)
	case "awen.next_unread_channel":
		return step_unread_channel(app, 1)
	case "awen.mark_all_read":
		return trigger_mark_all_read(app)
	}
	return false
}

@(private = "file")
switch_workspace_by_index :: proc(app: ^Desktop_App, idx: int) -> bool {
	if !is_signed_in(app) || idx < 0 {
		return false
	}
	target_ws := ""
	sync.mutex_lock(&app.client_state.mu)
	if idx < len(app.client_state.workspaces) {
		w := app.client_state.workspaces[idx]
		if w.id != "" && w.id != app.client_state.active_workspace_id {
			target_ws = strings.clone(w.id, context.temp_allocator)
		}
	}
	sync.mutex_unlock(&app.client_state.mu)
	if target_ws == "" {
		return false
	}
	app.ws_picker_open = false
	_ = cancel_editing_message(app, focus_composer = false)
	enqueue_job(app, {kind = .Switch_Workspace, str1 = target_ws})
	return true
}

on_key :: proc(ud: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	note_user_activity((^Desktop_App)(ud))
	if repeat || mods != {} {
		return false
	}
	app := (^Desktop_App)(ud)
	#partial switch key {
	case .Up:
		return edit_last_own_message(app)
	case .Escape:
		// Preferences Modal
		if app.prefs.open {
			close_preferences_modal(app)
			return true
		}
		// #41/#42 Header & Responsive
		if app.hdr.overflow_open {
			app.hdr.overflow_open = false
			return true
		}
		if cancel_editing_message(app) {
			return true
		}
		if app.agents.editing_draft_id != "" {
			app.agents.editing_draft_id = ""
			app.agents.editing_draft_in_thread = false
			app.agents.draft_edit_text = ""
			return true
		}
		if app.agents.settings_confirm_rev {
			app.agents.settings_confirm_rev = false
			return true
		}
		if app.agents.auto_form_open {
			app.agents.auto_form_open = false
			app.agents.auto_edit_id = ""
			return true
		}
		if app.hdr.right_is_overlay && app.right_panel != .None {
			app.right_panel = .None
			return true
		}
		return mark_active_channel_read(app)
	}
	return false
}

palette_rows :: proc(ud: rawptr, mode: sdlhost.Palette_Mode, query: string) -> []sdlhost.Palette_Row {
	app := (^Desktop_App)(ud)
	q := strings.to_lower(strings.trim_space(query), context.temp_allocator)
	n := 0

	sync.mutex_lock(&app.client_state.mu)
	defer sync.mutex_unlock(&app.client_state.mu)

	if mode.prefix == "#" {
		for ch in app.client_state.channels {
			if n >= MAX_PALETTE_ROWS { break }
			if q != "" && !strings.contains(strings.to_lower(ch.name, context.temp_allocator), q) {
				continue
			}
			app.palette_rows[n] = {
				label  = fmt.bprintf(app.palette_labels[n][:], "# %s", ch.name),
				detail = fmt.bprintf(app.palette_details[n][:], "%s", ch.topic),
				arg    = fmt.bprintf(app.palette_args[n][:], "%s", ch.id),
			}
			n += 1
		}
	} else if mode.prefix == "@" {
		for a in app.client_state.actors {
			if n >= MAX_PALETTE_ROWS { break }
			lh := strings.to_lower(a.handle, context.temp_allocator)
			ld := strings.to_lower(a.display_name, context.temp_allocator)
			if q != "" && !strings.contains(lh, q) && !strings.contains(ld, q) {
				continue
			}
			app.palette_rows[n] = {
				label  = fmt.bprintf(app.palette_labels[n][:], "@%s  %s", a.handle, a.display_name),
				detail = fmt.bprintf(app.palette_details[n][:], "%s", strings.to_lower(presence_label(actor_presence_locked(app, a.id)), context.temp_allocator)),
				arg    = fmt.bprintf(app.palette_args[n][:], "%s", a.handle),
			}
			n += 1
		}
	}
	return app.palette_rows[:n]
}

on_text_before_commit :: proc(ud: rawptr, prop: sdlhost.Text_Edit_Proposal) -> sdlhost.Text_Edit_Decision {
	app := (^Desktop_App)(ud)
	note_user_activity(app)
	// #35 Formatting, Block Markdown & Hotkeys:
	// Plain Enter in ID_COMPOSER_FIELD and ID_THREAD_FIELD is claimed by the
	// scoped keymap ("enter" -> awen.send_message / awen.send_thread_reply),
	// so Shift+Enter falls through natively here and inserts '\n' via .Accept.
	if prop.field_id == ID_SYNC_NOTE_FLD && prop.source == .Return {
		_ = handle_sync_text_changed(app, ID_SYNC_NOTE_FLD, prop.current_text)
		if submit_sync_note(app) {
			return {kind = .Replace, text = "", caret = 0}
		}
		return {kind = .Refuse}
	}
	if prop.field_id == ID_AGENT_HANDLE_FLD && prop.source == .Return {
		app.agent_handle_text = copy_into(app.agent_handle_buf[:], prop.current_text)
		if submit_spawn_agent(app) {
			return {kind = .Replace, text = "", caret = 0}
		}
		return {kind = .Refuse}
	}
	if prop.field_id == ID_AGENT_NAME_FLD && prop.source == .Return {
		app.agent_name_text = copy_into(app.agent_name_buf[:], prop.current_text)
		if submit_spawn_agent(app) {
			return {kind = .Replace, text = "", caret = 0}
		}
		return {kind = .Refuse}
	}
	if prop.field_id == ID_WS_NAME_FLD && prop.source == .Return {
		app.ws_rename_text = copy_into(app.ws_rename_buf[:], prop.current_text)
		_ = submit_rename_workspace(app)
		return {kind = .Refuse}
	}
	if prop.field_id == ID_NEW_CH_NAME_FLD && prop.source == .Return {
		app.new_ch_name_text = copy_into(app.new_ch_name_buf[:], prop.current_text)
		_ = submit_create_channel(app)
		return {kind = .Refuse}
	}
	if prop.field_id == ID_NEW_CH_TOPIC_FLD && prop.source == .Return {
		app.new_ch_topic_text = copy_into(app.new_ch_topic_buf[:], prop.current_text)
		_ = submit_create_channel(app)
		return {kind = .Refuse}
	}
	if prop.field_id == ID_NEW_DM_FILTER_FLD && prop.source == .Return {
		app.new_dm_filter_text = copy_into(app.new_dm_filter_buf[:], prop.current_text)
		if app.new_dm_selected_count > 0 {
			_ = submit_start_dm(app)
		} else if app.new_dm_row_count > 0 && app.new_dm_row_actor_ids[0] != "" {
			_ = new_dm_toggle_selected(app, app.new_dm_row_actor_ids[0])
		}
		return {kind = .Refuse}
	}
	// #36 Admin Tabs & Custom Emoji
	if prop.field_id == ID_CEMOJI_SLUG_FLD && prop.source == .Return {
		app.admin_ext.emoji_slug_text = copy_into(app.admin_ext.emoji_slug_buf[:], prop.current_text)
		_ = submit_upload_custom_emoji(app)
		return {kind = .Refuse}
	}
	// #32 Channel Details
	if dec, handled := handle_channel_details_text_before_commit(app, prop); handled {
		return dec
	}
	// #33 Status & Reminders
	if dec, handled := status_reminders_before_commit(app, prop); handled {
		return dec
	}
	// #45 Notifications Preferences v2
	if dec, handled := handle_preferences_text_before_commit(app, prop); handled {
		return dec
	}
	// #59 Agents
	if dec, handled := handle_agent_panels_before_commit(app, prop); handled {
		return dec
	}
	// #34 Search, Schedule, Forward & Drafts
	if prop.field_id == ID_SEARCH_FIELD && prop.source == .Return {
		app.search_text = copy_into(app.search_buf[:], prop.current_text)
		q := strings.trim_space(app.search_text)
		if q != "" {
			enqueue_job(app, {kind = .Run_Search, str1 = q})
		}
		return {kind = .Refuse}
	}
	if prop.field_id == ID_SCHED_BODY_FLD && prop.source == .Return {
		app.sched_body_text = copy_into(app.sched_body_buf[:], prop.current_text)
		_ = submit_schedule_message(app)
		return {kind = .Refuse}
	}
	if prop.field_id == ID_SCHED_MINS_FLD && prop.source == .Return {
		app.sched_mins_text = copy_into(app.sched_mins_buf[:], prop.current_text)
		app.sched_preset = .Custom_Minutes
		_ = submit_schedule_message(app)
		return {kind = .Refuse}
	}
	return {kind = .Accept}
}

on_text_commit :: proc(ud: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	app := (^Desktop_App)(ud)
	if !utf8.valid_string(new_text) {
		return false
	}
	switch id {
	case ID_SIGNIN_SERVER_FLD:
		app.server_url = copy_into(app.server_buf[:], new_text)
		return true
	case ID_SIGNIN_TOKEN_FLD:
		app.token_input = copy_into(app.token_buf[:], new_text)
		return true
	case ID_COMPOSER_FIELD:
		app.composer_text = copy_into(app.composer_buf[:], new_text)
		// #34 Search, Schedule, Forward & Drafts: persist channel draft as user types
		if app.editing_msg_id == "" {
			if cid := active_channel_id(app); cid != "" {
				set_channel_draft(app, cid, app.composer_text)
			}
		}
		trimmed := strings.trim_space(app.composer_text)
		if sync.atomic_load(&app.ws_started) && len(trimmed) > 0 && !strings.has_prefix(trimmed, "/") {
			cid := active_channel_id(app)
			if cid != "" {
				now := time.now()
				if !app.last_typing_sent_ok || cid != app.last_typing_ch || time.since(app.last_typing_sent_at) >= 3 * time.Second {
					client.ws_client_send_typing(&app.ws, cid)
					app.last_typing_sent_at = now
					app.last_typing_sent_ok = true
					app.last_typing_ch = copy_into(app.last_typing_ch_buf[:], cid)
				}
			}
		}
		return true
	case ID_THREAD_FIELD:
		sync.mutex_lock(&app.client_state.mu)
		cid := strings.clone(app.client_state.active_channel_id, context.temp_allocator)
		root_id := strings.clone(app.client_state.active_thread_root_id, context.temp_allocator)
		_, is_ext := active_thread_external_meta_locked(app)
		sync.mutex_unlock(&app.client_state.mu)
		effective_text := new_text
		if is_ext && !app.ext_ui.thread_internal_mode && strings.has_prefix(new_text, "// ") {
			app.ext_ui.thread_internal_mode = true
			app.thread_broadcast = false
			// The "// " stays in the draft (it is stripped at send time), so a draft restored
			// after switching threads still goes out as a note, never to the customer.
		}
		app.thread_text = copy_into(app.thread_buf[:], effective_text)
		// #34 Search, Schedule, Forward & Drafts: persist thread draft as user types
		if root_id != "" {
			set_thread_draft(app, root_id, app.thread_text)
		}
		trimmed := strings.trim_space(app.thread_text)
		// Internal notes are never announced as typing.
		if sync.atomic_load(&app.ws_started) && len(trimmed) > 0 && cid != "" && root_id != "" && !app.ext_ui.thread_internal_mode {
			now := time.now()
			if !app.last_thread_typing_sent_ok || root_id != app.last_thread_typing_root || time.since(app.last_thread_typing_sent_at) >= 3 * time.Second {
				client.ws_client_send_typing(&app.ws, cid, root_id)
				app.last_thread_typing_sent_at = now
				app.last_thread_typing_sent_ok = true
				app.last_thread_typing_root = copy_into(app.last_thread_typing_root_buf[:], root_id)
			}
		}
		return true
	case ID_SEARCH_FIELD:
		app.search_text = copy_into(app.search_buf[:], new_text)
		return true
	case ID_AGENT_HANDLE_FLD:
		app.agent_handle_text = copy_into(app.agent_handle_buf[:], new_text)
		return true
	case ID_AGENT_NAME_FLD:
		app.agent_name_text = copy_into(app.agent_name_buf[:], new_text)
		return true
	case ID_WS_NAME_FLD:
		app.ws_rename_text = copy_into(app.ws_rename_buf[:], new_text)
		return true
	case ID_NEW_CH_NAME_FLD:
		app.new_ch_name_text = copy_into(app.new_ch_name_buf[:], new_text)
		return true
	case ID_NEW_CH_TOPIC_FLD:
		app.new_ch_topic_text = copy_into(app.new_ch_topic_buf[:], new_text)
		return true
	case ID_NEW_DM_FILTER_FLD:
		app.new_dm_filter_text = copy_into(app.new_dm_filter_buf[:], new_text)
		return true
	// #36 Admin Tabs & Custom Emoji
	case ID_CEMOJI_SLUG_FLD:
		app.admin_ext.emoji_slug_text = copy_into(app.admin_ext.emoji_slug_buf[:], new_text)
		return true
	// #34 Search, Schedule, Forward & Drafts
	case ID_SCHED_BODY_FLD:
		app.sched_body_text = copy_into(app.sched_body_buf[:], new_text)
		return true
	case ID_SCHED_MINS_FLD:
		app.sched_mins_text = copy_into(app.sched_mins_buf[:], new_text)
		app.sched_preset = .Custom_Minutes
		return true
	case ID_FWD_NOTE_FLD:
		app.fwd_note_text = copy_into(app.fwd_note_buf[:], new_text)
		return true
	}
	// #32 Channel Details
	if handle_channel_details_text_commit(app, id, new_text) {
		return true
	}
	// #33 Status & Reminders
	if status_reminders_text_commit(app, id, new_text) {
		return true
	}
	// #45 Notifications Preferences v2
	if handle_preferences_text_commit(app, id, new_text) {
		return true
	}
	// #59 Agents
	if handle_agent_panels_text_commit(app, id, new_text) {
		return true
	}
	// #37 Native LiveKit Syncs
	if handle_sync_text_changed(app, id, new_text) {
		return true
	}
	return false
}

on_text_selection :: proc(ud: rawptr, sel: sdlhost.Text_Selection) -> bool {
	app := (^Desktop_App)(ud)
	focused := sel.active && sel.id == ID_COMPOSER_FIELD
	th_focused := sel.active && sel.id == ID_THREAD_FIELD
	// #35 Formatting, Block Markdown & Hotkeys + P2 Thread Composer Focus
	// Dagda paints selection changes itself. Keep the endpoints for formatting,
	// but avoid rebuilding the canvas for each character crossed during a drag.
	changed := focused != app.composer_focused || th_focused != app.polish.thread_focused
	if focused && (sel.caret != app.composer_caret || sel.anchor != app.composer_anchor) {
		// Refresh suggestions at a caret, or remove an existing popup once.
		changed = changed || sel.anchor == sel.caret || app.ac_count > 0
	}
	app.composer_focused = focused
	app.polish.thread_focused = th_focused
	if focused {
		app.composer_anchor = sel.anchor
		app.composer_caret = sel.caret
	}
	if focused && (app.emoji_picker_open || app.msg_popover_mode != .None) {
		app.emoji_picker_open = false
		app.emoji_picker_msg_id = ""
		// Hover Pill
		close_msg_popovers(app)
		changed = true
	}
	if app.composer_dismiss >= 0 {
		kind, at, _ := detect_composer_token(app.composer_text, app.composer_caret)
		if kind == .None || at != app.composer_dismiss {
			app.composer_dismiss = -1
		}
	}
	return changed
}

on_popover :: proc(ud: rawptr, ev: sdlhost.Popover_Event) -> bool {
	app := (^Desktop_App)(ud)
	// #41/#42 Header & Responsive
	if handle_header_overflow_popover(app, ev) {
		return true
	}
	// #32 Channel Details
	if handle_channel_notif_popover(app, ev) {
		return true
	}
	// Hover Pill
	if handle_msg_hover_popover(app, ev) {
		return true
	}
	if ev.popover_id == ID_WS_POP {
		switch ev.kind {
		case .Highlight:
			return false
		case .Dismiss:
			app.ws_picker_open = false
			return true
		case .Accept:
			app.ws_picker_open = false
			if ev.item_id == ID_WS_POP_ADMIN {
				open_admin_panel(app, .Agents)
				return true
			}
			if ev.item_id == ID_WS_POP_INVITE {
				open_people_and_invites(app)
				return true
			}
			// Preferences Modal
			if ev.item_id == ID_PREFS_WS_POP_ITEM {
				open_preferences_modal(app)
				return true
			}
			idx := int(ev.item_id - ID_WS_POP_ITEM_BASE)
			if idx >= 0 && idx < app.ws_pop_count {
				wid := app.ws_pop_ws_ids[idx]
				if wid != "" {
					_ = cancel_editing_message(app, focus_composer = false)
					enqueue_job(app, {kind = .Switch_Workspace, str1 = wid})
				}
			}
			return true
		}
		return false
	}
	if ev.popover_id == ID_EMOJI_POP {
		switch ev.kind {
		case .Highlight:
			return false
		case .Dismiss:
			app.emoji_picker_open = false
			app.emoji_picker_msg_id = ""
			return true
		case .Accept:
			msg_id := app.emoji_picker_msg_id
			app.emoji_picker_open = false
			app.emoji_picker_msg_id = ""
			// #36 Admin Tabs & Custom Emoji: support workspace custom emoji reactions
			if ev.item_id >= ID_CEMOJI_RX_BASE && ev.item_id < ID_CEMOJI_RX_BASE + dagda.Object_Id(app.admin_ext.rx_custom_count) {
				cidx := int(ev.item_id - ID_CEMOJI_RX_BASE)
				slug := string(app.admin_ext.rx_custom_slugs[cidx][:app.admin_ext.rx_custom_lens[cidx]])
				if slug != "" && msg_id != "" {
					toggle_message_reaction(app, msg_id, fmt.tprintf(":%s:", slug))
				}
				return true
			}
			idx := int(ev.item_id - ID_EMOJI_ITEM_BASE)
			if idx >= 0 && idx < len(EMOJI_PICKER_LIST) && msg_id != "" {
				toggle_message_reaction(app, msg_id, EMOJI_PICKER_LIST[idx])
			}
			return true
		}
		return false
	}
	if ev.popover_id != ID_AUTOCOMPLETE_POP {
		return false
	}
	switch ev.kind {
	case .Highlight:
		return false
	case .Dismiss:
		// #40 Unified Composer: don't poison composer_dismiss on transient Anchor_Hidden
		// while request_text_selection is focusing ID_COMPOSER_FIELD from @ / 😊 clicks.
		if ev.reason != .Anchor_Hidden {
			app.composer_dismiss = app.ac_token_at
		}
		return true
	case .Accept:
		idx := int(ev.item_id - ID_POPOVER_ITEM_BASE)
		if idx < 0 || idx >= app.ac_count || app.ac_token_at < 0 {
			return false
		}
		inserted := strings.trim_right(string(app.ac_inserts[idx][:]), "\x00")
		at := app.ac_token_at
		caret := clamp(app.composer_caret, at, len(app.composer_text))
		next := strings.concatenate({app.composer_text[:at], inserted, app.composer_text[caret:]}, context.temp_allocator)
		app.composer_text = copy_into(app.composer_buf[:], next)
		app.composer_caret = min(at + len(inserted), len(app.composer_text))
		app.composer_anchor = app.composer_caret
		app.composer_dismiss = -1
		_ = sdlhost.request_text_selection(ID_COMPOSER_FIELD, app.composer_caret, app.composer_caret)
		return true
	}
	return false
}

// Handles awen://auth/callback?code=... deep links (#350).
on_open_url :: proc(ud: rawptr, url: string) -> bool {
	app := (^Desktop_App)(ud)
	if code, ok := client.parse_auth_callback_code(url, context.temp_allocator); ok {
		srv := strings.trim_space(app.server_url)
		if srv == "" {
			srv = "https://chat.visioffice.app"
		}
		enqueue_job(app, {kind = .Exchange_Native_Code, str1 = srv, str2 = code})
		return true
	}
	return false
}

on_second_instance :: proc(ud: rawptr, args: []string) -> bool {
	app := (^Desktop_App)(ud)
	for arg in args {
		if strings.has_prefix(arg, "awen://") {
			_ = on_open_url(app, arg)
		}
	}
	_ = sdlhost.show_window()
	return true
}

on_notification :: proc(ud: rawptr, ev: sdlhost.Notification_Event) -> bool {
	app := (^Desktop_App)(ud)
	// Notification ID format: "awen-msg-<seq>-<channel_id>".
	if strings.has_prefix(ev.id, "awen-msg-") {
		rest := ev.id[len("awen-msg-"):]
		if dash := strings.index_byte(rest, '-'); dash >= 0 && dash + 1 < len(rest) {
			enqueue_job(app, {kind = .Select_Channel, str1 = rest[dash + 1:]})
		}
	}
	return true
}

// Hover Pill: passive pointer hover handler (keeps Profile Card gap bridge smooth while open).
on_hover :: proc(ud: rawptr, ev: sdlhost.Hover_Event) {
	app := (^Desktop_App)(ud)
	note_user_activity(app)
	if handle_msg_hover(app, ev) {
		_ = sdlhost.request_rebuild(app.rebuild_handle)
	}
}

// Dagda v0.19 native hover-target transition callback: handles window leave, touch clear,
// scroll under a stationary pointer, row deletion/movement, and driver hover-set ops.
on_hover_change :: proc(ud: rawptr, change: sdlhost.Hover_Change) -> bool {
	app := (^Desktop_App)(ud)
	return handle_msg_hover_change(app, change)
}

on_appearance :: proc(ud: rawptr, ap: dagda.System_Appearance) {
	app := (^Desktop_App)(ud)
	if app.theme_forced {
		return
	}
	scheme := controls.Scheme.Dark
	if ap.color_scheme == .Light {
		scheme = .Light
	}
	apply_scheme(app, scheme)
}

keep_text_focus :: proc(_: rawptr, hit: sdlhost.Hover_Event) -> bool {
	// #35 Formatting, Block Markdown & Hotkeys + #40 Unified Composer + P2 Thread Composer + #114 External Threads
	return hit.has_target && (hit.target_id == ID_SIGNIN_REVEAL_BTN || hit.target_id == ID_COMPOSER_SEND || hit.target_id == ID_EDIT_CANCEL_BTN || hit.target_id == ID_THREAD_SEND || hit.target_id == ID_THREAD_BROADCAST || is_fmt_toolbar_id(hit.target_id) || is_unified_composer_keep_focus_id(hit.target_id) || is_external_thread_keep_focus_id(hit.target_id))
}

on_ready :: proc(ud: rawptr, handle: sdlhost.Rebuild_Handle) {
	app := (^Desktop_App)(ud)
	app.rebuild_handle = handle
	if !app.theme_forced {
		ap := sdlhost.system_appearance()
		if ap.color_scheme == .Light {
			apply_scheme(app, .Light)
			_ = sdlhost.request_rebuild(handle)
		}
	}
	app.worker_thr = thread.create_and_start_with_data(app, worker_main)

	// Auto-connect when CLI/env token was provided, else try OS credential store (#351).
	if app.token_input != "" && app.server_url != "" {
		enqueue_job(app, {
			kind = .Connect_Token,
			str1 = app.server_url,
			str2 = app.token_input,
			str3 = app.initial_ws_id,
			flag = false,
		})
	} else {
		enqueue_job(app, {kind = .Load_Saved_Creds})
	}
	updater_trigger_startup_check(app)
}

init_menus_and_actions :: proc(app: ^Desktop_App) {
	app.app_menu_items = {
		{info = {id = ID_MENU_SWITCHER, role = "menu.switcher"}, text = "&Quick Switcher", enabled = true},
		// Preferences Modal
		{info = {id = ID_PREFS_MENU_ITEM, role = "menu.preferences"}, text = "&Preferences…", enabled = true},
		// Auto-Updater
		{info = {id = ID_MENU_CHECK_UPDATES, role = "menu.check_updates"}, text = "Check for &Updates…", enabled = true},
		{info = {id = ID_MENU_MUTE, role = "menu.mute"}, text = "&Mute Notifications", enabled = true},
		{info = {id = ID_MENU_ACCOUNT, role = "menu.account"}, text = "&Account Settings…", enabled = true},
		{info = {id = ID_MENU_SIGNOUT, role = "menu.signout"}, text = "&Sign Out", enabled = true},
		{info = {id = ID_MENU_QUIT, role = "menu.quit"}, text = "&Quit Awen", enabled = true},
	}
	// On macOS (menu_bar = .Platform), Dagda merges standard Cut/Copy/Paste/Select All
	// into the Edit menu alongside Find (#352).
	app.edit_menu_items = {
		{info = {id = ID_MENU_EDIT_FIND, role = "menu.find"}, text = "&Find in Workspace...", enabled = true},
	}
	app.view_menu_items = {
		{info = {id = ID_MENU_SEARCH, role = "menu.search"}, text = "&Search Messages", enabled = true},
		{info = {id = ID_MENU_THREADS, role = "menu.threads"}, text = "&Threads", enabled = true},
		{info = {id = ID_MENU_ACTIVITY, role = "menu.activity"}, text = "&Activity", enabled = true},
		{info = {id = ID_MENU_LATER, role = "menu.later"}, text = "&Saved for Later", enabled = true},
		{info = {id = ID_MENU_TOGGLE_SIDE, role = "menu.sidebar"}, text = "Show &Sidebar", enabled = true},
	}
	app.help_menu_items = {
		{info = {id = ID_MENU_SHORTCUTS, role = "menu.shortcuts"}, text = "&Keyboard Shortcuts", enabled = true},
	}
	app.menus = {
		{text = "&Awen", items = app.app_menu_items[:]},
		{text = "&Edit", items = app.edit_menu_items[:]},
		{text = "&View", items = app.view_menu_items[:]},
		{text = "&Help", items = app.help_menu_items[:]},
	}
	app.menu_shortcuts = {
		{item_id = ID_MENU_EDIT_FIND, shortcut = .Find},
	}
	app.brand_stops = {
		{position = 0.0, color = {99, 102, 241, 255}},  // Indigo #6366F1
		{position = 1.0, color = {56, 189, 248, 255}},  // Sky    #38BDF8
	}
	app.logo_tile_stops = {
		{position = 0.0, color = {30, 39, 59, 255}},    // Midnight #1E273B
		{position = 1.0, color = {17, 22, 35, 255}},    // Deep     #111623
	}
	brand_grad := dagda.Gradient{
		kind          = .Linear,
		angle_degrees = 135,
		stops         = app.brand_stops[:],
	}
	logo_tile_grad := dagda.Gradient{
		kind          = .Linear,
		angle_degrees = 180,
		stops         = app.logo_tile_stops[:],
	}
	app.gradients = {
		{id = ID_SIGNIN_MARK_BG, gradient = logo_tile_grad},
		{id = ID_WS_MARK_BG,     gradient = brand_grad},
	}

	app.actions = {
		{name = "awen.search",            label = "Search Messages"},
		{name = "awen.threads",           label = "Open Threads"},
		{name = "awen.activity",          label = "Open Activity"},
		{name = "awen.later",             label = "Open Saved for Later"},
		{name = "awen.toggle_sidebar",    label = "Toggle Sidebar"},
		{name = "awen.toggle_menubar",    label = "Toggle Menu Bar"},
		{name = "awen.prev_channel",      label = "Previous Channel"},
		{name = "awen.next_channel",      label = "Next Channel"},
		{name = "awen.jam",               label = "Start or Join Sync"},
		{name = "awen.upload",            label = "Attach File"},
		{name = "awen.open_channel",      label = "Jump to Channel"},
		{name = "awen.open_dm",           label = "Direct Message"},
		{name = "awen.account_settings",  label = "Account Settings"},
		{name = "awen.sign_out",          label = "Sign Out"},
		{name = "awen.edit_last_message", label = "Edit Last Message"},
		{name = "awen.cancel_edit",       label = "Cancel Editing Message"},
		{name = "awen.switch_ws_1",       label = "Switch to Entity 1"},
		{name = "awen.switch_ws_2",       label = "Switch to Entity 2"},
		{name = "awen.switch_ws_3",       label = "Switch to Entity 3"},
		{name = "awen.switch_ws_4",       label = "Switch to Entity 4"},
		{name = "awen.switch_ws_5",       label = "Switch to Entity 5"},
		{name = "awen.switch_ws_6",       label = "Switch to Entity 6"},
		{name = "awen.switch_ws_7",       label = "Switch to Entity 7"},
		{name = "awen.switch_ws_8",       label = "Switch to Entity 8"},
		{name = "awen.switch_ws_9",       label = "Switch to Entity 9"},
		{name = "awen.admin",             label = "Workspace Settings & AI Agents"},
		{name = "awen.new_channel",       label = "Create Channel"},
		{name = "awen.new_dm",            label = "New Direct Message"},
		{name = "awen.invite_people",     label = "Manage People & Invites"},
		// #36 Admin Tabs & Custom Emoji
		{name = "awen.archived_channels", label = "Archived Channels"},
		{name = "awen.audit_log",         label = "Workspace Audit Log"},
		{name = "awen.custom_emoji",      label = "Custom Workspace Emoji"},
		// #32 Channel Details
		{name = "awen.channel_details",   label = "Channel Details & Members"},
		// #33 Status & Reminders
		{name = "awen.status_picker",     label = "Set Status & Do Not Disturb"},
		{name = "awen.reminders",         label = "Reminders"},
		// #35 Formatting, Block Markdown & Hotkeys
		{name = "awen.fmt_bold",            label = "Format: Bold"},
		{name = "awen.fmt_italic",          label = "Format: Italic"},
		{name = "awen.fmt_strike",          label = "Format: Strikethrough"},
		{name = "awen.fmt_code",            label = "Format: Inline Code"},
		{name = "awen.fmt_quote",           label = "Format: Blockquote"},
		{name = "awen.fmt_bullet",          label = "Format: Bulleted List"},
		{name = "awen.send_message",        label = "Send Message"},
		{name = "awen.send_thread_reply",   label = "Send Thread Reply"},
		{name = "awen.prev_unread_channel", label = "Previous Unread Channel"},
		{name = "awen.next_unread_channel", label = "Next Unread Channel"},
		{name = "awen.mark_all_read",       label = "Mark All Channels Read"},
		// #34 Search, Schedule, Forward & Drafts
		{name = "awen.scheduled",           label = "Scheduled Messages"},
		// Preferences Modal
		{name = "awen.preferences",         label = "Preferences"},
		// #37 Native LiveKit Syncs
		{name = "awen.sync_toggle_mic",     label = "Toggle Sync Microphone"},
		{name = "awen.sync_panel",          label = "Toggle Live Sync Panel"},
		{name = "awen.sync_leave",          label = "Leave Active Sync"},
		// Auto-Updater
		{name = "awen.check_updates",       label = "Check for Updates"},
	}
	app.palette_info = {
		{name = "awen.search",            category = "Navigation"},
		{name = "awen.threads",           category = "Navigation"},
		{name = "awen.activity",          category = "Navigation"},
		{name = "awen.later",             category = "Navigation"},
		{name = "awen.toggle_sidebar",    category = "View"},
		{name = "awen.toggle_menubar",    category = "View"},
		{name = "awen.prev_channel",      category = "Navigation"},
		{name = "awen.next_channel",      category = "Navigation"},
		{name = "awen.jam",               category = "Workspace"},
		{name = "awen.upload",            category = "Composer"},
		{name = "awen.open_channel",      category = "Navigation"},
		{name = "awen.open_dm",           category = "Navigation"},
		{name = "awen.account_settings",  category = "Account"},
		{name = "awen.sign_out",          category = "Account"},
		{name = "awen.edit_last_message", category = "Messages"},
		{name = "awen.cancel_edit",       category = "Messages"},
		{name = "awen.switch_ws_1",       category = "Workspace"},
		{name = "awen.switch_ws_2",       category = "Workspace"},
		{name = "awen.switch_ws_3",       category = "Workspace"},
		{name = "awen.switch_ws_4",       category = "Workspace"},
		{name = "awen.switch_ws_5",       category = "Workspace"},
		{name = "awen.switch_ws_6",       category = "Workspace"},
		{name = "awen.switch_ws_7",       category = "Workspace"},
		{name = "awen.switch_ws_8",       category = "Workspace"},
		{name = "awen.switch_ws_9",       category = "Workspace"},
		{name = "awen.admin",             category = "Workspace"},
		{name = "awen.new_channel",       category = "Workspace"},
		{name = "awen.new_dm",            category = "Navigation"},
		{name = "awen.invite_people",     category = "Workspace"},
		// #36 Admin Tabs & Custom Emoji
		{name = "awen.archived_channels", category = "Workspace"},
		{name = "awen.audit_log",         category = "Workspace"},
		{name = "awen.custom_emoji",      category = "Workspace"},
		// #32 Channel Details
		{name = "awen.channel_details",   category = "Channel"},
		// #33 Status & Reminders
		{name = "awen.status_picker",     category = "Account"},
		{name = "awen.reminders",         category = "Navigation"},
		// #35 Formatting, Block Markdown & Hotkeys
		{name = "awen.fmt_bold",            category = "Composer"},
		{name = "awen.fmt_italic",          category = "Composer"},
		{name = "awen.fmt_strike",          category = "Composer"},
		{name = "awen.fmt_code",            category = "Composer"},
		{name = "awen.fmt_quote",           category = "Composer"},
		{name = "awen.fmt_bullet",          category = "Composer"},
		{name = "awen.send_message",        category = "Composer"},
		{name = "awen.send_thread_reply",   category = "Composer"},
		{name = "awen.prev_unread_channel", category = "Navigation"},
		{name = "awen.next_unread_channel", category = "Navigation"},
		{name = "awen.mark_all_read",       category = "Navigation"},
		// #34 Search, Schedule, Forward & Drafts
		{name = "awen.scheduled",           category = "Messages"},
		// Preferences Modal
		{name = "awen.preferences",         category = "Account"},
		// #37 Native LiveKit Syncs
		{name = "awen.sync_toggle_mic",     category = "Sync"},
		{name = "awen.sync_panel",          category = "Sync"},
		{name = "awen.sync_leave",          category = "Sync"},
		// Auto-Updater
		{name = "awen.check_updates",       category = "App"},
	}
	app.key_contexts = {
		{id = ID_COMPOSER_FIELD, name = "composer"},
		// #35 Formatting, Block Markdown & Hotkeys
		{id = ID_THREAD_FIELD,   name = "thread_composer"},
	}
	app.palette_modes = {
		{prefix = "#", label = "Jump to channel", action = "awen.open_channel"},
		{prefix = "@", label = "Direct message",  action = "awen.open_dm"},
		{prefix = ">", label = "Commands",        commands = true},
	}
	app.action_controls = {
		{id = ID_SIDEBAR_JUMP,      action = "dagda.show_palette"},
		{id = ID_SIDEBAR_JUMP_ICON, action = "dagda.show_palette"},
		{id = ID_SIDEBAR_JUMP_KBD,  action = "dagda.show_palette"},
		{id = ID_MENU_SWITCHER,     action = "dagda.show_palette"},
		{id = ID_MENU_SHORTCUTS,    action = "dagda.show_keymap"},
		{id = ID_MENU_SEARCH,       action = "awen.search"},
		{id = ID_MENU_THREADS,      action = "awen.threads"},
		{id = ID_MENU_ACTIVITY,     action = "awen.activity"},
		{id = ID_MENU_LATER,        action = "awen.later"},
		{id = ID_MENU_TOGGLE_SIDE,  action = "awen.toggle_sidebar"},
		// Preferences Modal
		{id = ID_PREFS_MENU_ITEM,    action = "awen.preferences"},
		// Auto-Updater
		{id = ID_MENU_CHECK_UPDATES, action = "awen.check_updates"},
	}
	register_ui_svg_icons(app)
	init_ui_transitions(app)

	app.tray_items = {
		{info = {id = ID_MENU_OPEN, role = "tray.open"}, text = "&Open Awen", enabled = true},
		{info = {id = ID_MENU_MUTE, role = "tray.mute"}, text = "&Mute Notifications", enabled = true},
		sdlhost.TRAY_SEPARATOR,
		{info = {id = ID_MENU_QUIT, role = "tray.quit"}, text = "&Quit", enabled = true},
	}
	app.tray = {
		enabled       = true,
		close_to_tray = app.close_to_tray,
		icon          = {id = 1, format = .PNG, bytes = TRAY_ICON_PNG},
		unread_icon   = {id = 2, format = .PNG, bytes = TRAY_UNREAD_ICON_PNG},
		items         = app.tray_items[:],
	}
}

main :: proc() {
	configure_ui_font()
	opts, app_argv, ok := sdlhost.parse_cli_args_split(os.args[1:], context.allocator)
	if !ok {
		fmt.eprintln("usage: awen-desktop [dagda flags] [--server URL] [--token TOKEN] [--workspace ID] [--theme dark|light] [--no-close-to-tray] [--no-single-instance]")
		os.exit(2)
	}
	defer delete(app_argv)

	app := new(Desktop_App)
	defer free(app)
	client.state_init(&app.client_state)
	defer client.state_destroy(&app.client_state)
	app.jobs = make([dynamic]Net_Job)
	app.search_hits = make([dynamic]protocol.Search_Hit)
	app.timeline_items = make([dynamic]Timeline_Item)
	app.timeline_id_to_idx = make(map[dagda.Object_Id]int)
	app.timeline_row_had_footer = make(map[dagda.Object_Id]bool)
	app.pending_attachments = make([dynamic]Pending_Attachment)
	// #36 Admin Tabs & Custom Emoji
	admin_ext_init(app)
	// #59 Agents
	agents_ui_init(app)
	// #37 Native LiveKit Syncs
	sync_media_init(app)
	app.next_image_id = 100
	// #34 Search, Schedule, Forward & Drafts
	init_schedule_forward_drafts(app)
	app.drafts_persist_disabled = len(opts.snap_path) > 0 || len(opts.tree_path) > 0 || len(opts.final_frame_dir) > 0
	if !app.drafts_persist_disabled {
		_ = load_drafts_from_disk(app)
	}
	// Preferences Modal: initialize defaults and load persisted preferences.json
	init_preferences(app)
	app.prefs.persist_disabled = app.drafts_persist_disabled
	if !app.prefs.persist_disabled {
		_ = load_preferences_from_disk(app)
	}
	// Auto-Updater: initialize signed Ed25519 updater (skip silent startup check in headless snap/tree mode).
	updater_init(app)
	app.upd.auto_check_enabled = !app.drafts_persist_disabled
	defer {
		updater_destroy(app)
		sync_media_destroy(app)
		agents_ui_destroy(app)
		admin_ext_destroy(app)
		destroy_schedule_forward_drafts(app)
		destroy_attachment_state(app)
		delete(app.jobs)
		delete(app.search_hits)
		delete(app.timeline_items)
		delete(app.timeline_id_to_idx)
		delete(app.timeline_row_had_footer)
		client.api_client_destroy(&app.api)
	}

	app.composer_dismiss = -1
	app.ac_token_at = -1
	app.last_unread_div_row = -1
	app.close_to_tray = true
	tray_forced := false
	use_single_instance := true
	scheme := controls.Scheme.Dark

	// Defaults from environment (AWEN_URL / AWEN_TOKEN / AWEN_WORKSPACE).
	default_srv := "https://chat.visioffice.app"
	if env_u, has_u := os.lookup_env("AWEN_URL", context.temp_allocator); has_u && len(env_u) > 0 {
		default_srv = env_u
	}
	app.server_url = copy_into(app.server_buf[:], default_srv)
	if env_t, has_t := os.lookup_env("AWEN_TOKEN", context.temp_allocator); has_t && len(env_t) > 0 {
		app.token_input = copy_into(app.token_buf[:], env_t)
	}
	if env_w, has_w := os.lookup_env("AWEN_WORKSPACE", context.temp_allocator); has_w && len(env_w) > 0 {
		app.initial_ws_id = env_w
	}

	launch_urls := make([dynamic]string, 0, 2, context.temp_allocator)
	for i := 0; i < len(app_argv); i += 1 {
		arg := app_argv[i]
		if arg == "--server" && i + 1 < len(app_argv) {
			i += 1
			app.server_url = copy_into(app.server_buf[:], app_argv[i])
		} else if arg == "--token" && i + 1 < len(app_argv) {
			i += 1
			app.token_input = copy_into(app.token_buf[:], app_argv[i])
		} else if arg == "--workspace" && i + 1 < len(app_argv) {
			i += 1
			app.initial_ws_id = app_argv[i]
		} else if arg == "--theme" && i + 1 < len(app_argv) {
			i += 1
			app.theme_forced = true
			if app_argv[i] == "light" {
				scheme = .Light
			} else {
				scheme = .Dark
			}
		} else if arg == "--no-close-to-tray" {
			app.close_to_tray = false
			tray_forced = true
		} else if arg == "--no-single-instance" {
			use_single_instance = false
		} else if strings.has_prefix(arg, "awen://") {
			append(&launch_urls, arg)
		}
	}

	app.menus_hidden = ODIN_OS != .Darwin
	apply_scheme(app, scheme)
	init_menus_and_actions(app)
	// Preferences Modal: apply loaded preferences while respecting CLI overrides.
	apply_preferences_to_app(app, skip_theme = app.theme_forced, skip_tray = tray_forced)
	if app.theme_forced {
		apply_scheme(app, scheme)
	}

	app.editable_targets = {
		ID_SIGNIN_SERVER_FLD,
		ID_SIGNIN_TOKEN_FLD,
		ID_COMPOSER_FIELD,
		ID_THREAD_FIELD,
		ID_SEARCH_FIELD,
		ID_AGENT_HANDLE_FLD,
		ID_AGENT_NAME_FLD,
		ID_WS_NAME_FLD,
		ID_NEW_CH_NAME_FLD,
		ID_NEW_CH_TOPIC_FLD,
		ID_NEW_DM_FILTER_FLD,
		// #36 Admin Tabs & Custom Emoji
		ID_CEMOJI_SLUG_FLD,
		// #32 Channel Details
		ID_CH_DET_NAME_FLD,
		ID_CH_DET_TOPIC_FLD,
		// #33 Status & Reminders
		ID_STATUS_EMOJI_FLD,
		ID_STATUS_TEXT_FLD,
		ID_REM_TEXT_FLD,
		// #34 Search, Schedule, Forward & Drafts
		ID_SCHED_BODY_FLD,
		ID_SCHED_MINS_FLD,
		ID_FWD_NOTE_FLD,
		// #45 Notifications Preferences v2
		ID_PREFS_NOTIF_KEYWORDS_FLD,
		// #59 Agents
		ID_DRAFT_EDIT_FLD,
		ID_SPAWN_INSTR_FLD,
		ID_AG_SET_INSTR_FLD,
		ID_AG_SET_MODEL_FLD,
		ID_AG_SET_BUDGET_FLD,
		ID_AG_SET_AUTO_SCHED_FLD,
		ID_AG_SET_AUTO_TZ_FLD,
		ID_AG_SET_AUTO_PROMPT_FLD,
		// #37 Native LiveKit Syncs
		ID_SYNC_NOTE_FLD,
	}
	app.multiline_targets = {
		ID_COMPOSER_FIELD,
		ID_THREAD_FIELD,
		ID_DRAFT_EDIT_FLD,
		ID_SPAWN_INSTR_FLD,
		ID_AG_SET_INSTR_FLD,
		ID_AG_SET_AUTO_PROMPT_FLD,
	}
	init_desktop_field_styles(app)
	app.placeholders = {
		{id = ID_SIGNIN_SERVER_FLD, text = "https://chat.visioffice.app"},
		{id = ID_SIGNIN_TOKEN_FLD,  text = "awen_dev_... or awen_pat_..."},
		{id = ID_COMPOSER_FIELD,    text = "Message channel… (Enter to send, / for commands, @ to mention)"},
		{id = ID_THREAD_FIELD,      text = "Reply in thread…"},
		{id = ID_SEARCH_FIELD,      text = "Search (from:@user in:#chan has:link)…"},
		{id = ID_AGENT_HANDLE_FLD,  text = "codex-bot"},
		{id = ID_AGENT_NAME_FLD,    text = "Codex Bot"},
		{id = ID_WS_NAME_FLD,       text = "Workspace display name"},
		{id = ID_NEW_CH_NAME_FLD,   text = "engineering"},
		{id = ID_NEW_CH_TOPIC_FLD,  text = "What happens in this room?"},
		{id = ID_NEW_DM_FILTER_FLD, text = "Search people or AI agents…"},
		// #36 Admin Tabs & Custom Emoji
		{id = ID_CEMOJI_SLUG_FLD,   text = "ship_it"},
		// #32 Channel Details
		{id = ID_CH_DET_NAME_FLD,   text = "channel-name"},
		{id = ID_CH_DET_TOPIC_FLD,  text = "Add a channel topic…"},
		// #33 Status & Reminders
		{id = ID_STATUS_EMOJI_FLD,  text = "😀"},
		{id = ID_STATUS_TEXT_FLD,   text = "In a meeting, Deep focus…"},
		{id = ID_REM_TEXT_FLD,      text = "Follow up on deploy…"},
		// #34 Search, Schedule, Forward & Drafts
		{id = ID_SCHED_BODY_FLD,    text = "Message to schedule…"},
		{id = ID_SCHED_MINS_FLD,    text = "30"},
		{id = ID_FWD_NOTE_FLD,      text = "Add a note (optional)…"},
		// #45 Notifications Preferences v2
		{id = ID_PREFS_NOTIF_KEYWORDS_FLD, text = "outage, invoice, deploy"},
		// #59 Agents
		{id = ID_DRAFT_EDIT_FLD,         text = "Edit agent draft…"},
		{id = ID_SPAWN_INSTR_FLD,        text = "Describe the agent's role and guidelines…"},
		{id = ID_AG_SET_INSTR_FLD,       text = "Describe the agent's role and instructions…"},
		{id = ID_AG_SET_MODEL_FLD,       text = "anthropic/claude-opus-5-5"},
		{id = ID_AG_SET_BUDGET_FLD,      text = "Unlimited"},
		{id = ID_AG_SET_AUTO_SCHED_FLD,  text = "0 9 * * 1-5"},
		{id = ID_AG_SET_AUTO_TZ_FLD,     text = "UTC"},
		{id = ID_AG_SET_AUTO_PROMPT_FLD, text = "Summarize yesterday's updates…"},
		// #37 Native LiveKit Syncs
		{id = ID_SYNC_NOTE_FLD,          text = "Add a note to transcript…"},
	}
	app.url_schemes = {URL_SCHEME}
	// #40 Unified Composer: initialize seamless composer field colors & placeholder color
	sync_composer_field_colors(app)

	// Pre-populate first frame layout so initial slice descriptors are populated.
	_ = build_canvas(app)

	single_cfg := sdlhost.Single_Instance_Config{}
	if use_single_instance {
		single_cfg = {
			app_id          = APP_ID,
			launch_args     = launch_urls[:],
			has_launch_args = true,
		}
	}

	handle_storage: sdlhost.Rebuild_Handle
	// Dagda v0.22.0+ shrinks a window that wouldn't fit to the screen (#446).
	host_app := sdlhost.App{
		title                    = "Awen",
		width                    = i32(DEFAULT_WIN_W),
		height                   = i32(DEFAULT_WIN_H),
		user_data                = app,
		canvas                   = build_canvas,
		handle                   = on_handle,
		// Hover Pill + P2 Focus Reveal & Cursor Audit + Dagda v0.19 on_hover_change
		on_hover                 = on_hover,
		on_hover_change          = on_hover_change,
		on_focus_change          = on_focus_change,
		pointer_shape            = on_pointer_shape,
		transitions              = app.polish.transitions[:],
		reduced_motion           = .Auto,
		on_ready                 = on_ready,
		updater                  = &app.upd.updater,
		on_appearance            = on_appearance,
		rebuild_handle           = &handle_storage,
		text_edit                = {enabled = true, on_commit = on_text_commit},
		on_text_before_commit    = on_text_before_commit,
		on_text_selection        = on_text_selection,
		keep_text_focus_on_press = keep_text_focus,
		editable_text_targets    = app.editable_targets[:],
		multiline_text_targets   = app.multiline_targets[:],
		wrap_text_targets        = app.wrap_targets[:],
		selectable_text_targets  = app.selectable_targets[:],
		field_styles             = app.field_styles[:],
		// #40 Unified Composer: transparent seamless ID_COMPOSER_FIELD
		field_editing_colors     = app.composer_field_colors[:],
		masked_fields            = app.masked_fields[:],
		text_placeholders        = app.placeholders[:],
		text_links               = app.text_links[:],
		styled_texts             = app.styled_texts[:],
		graphics                 = app.graphics[:],
		gradients                = app.gradients[:],
		images                   = app.dagda_images[:],
		on_image                 = on_image_decoded,
		label_styles             = app.label_styles[:],
		button_styles            = app.button_styles[:],
		scroll_containers        = app.scroll_containers[:],
		popovers                 = app.popovers[:],
		on_popover               = on_popover,
		tooltips                 = app.tooltips[:],
		menus                    = app.menus[:],
		menu_bar                 = .Platform,
		menus_hidden             = &app.menus_hidden,
		menu_checks              = app.menu_checks[:],
		menu_shortcuts           = app.menu_shortcuts[:],
		actions                  = app.actions[:],
		on_action                = on_action,
		on_key                   = on_key,
		action_controls          = app.action_controls[:],
		key_contexts             = app.key_contexts[:],
		keymap                   = AWEN_KEYMAP,
		command_palette          = {
			enabled = true,
			modes   = app.palette_modes[:],
			rows    = palette_rows,
			info    = app.palette_info[:],
		},
		tray                     = &app.tray,
		single_instance          = single_cfg,
		url_schemes              = app.url_schemes[:],
		on_open_url              = on_open_url,
		on_second_instance       = on_second_instance,
		on_notification          = on_notification,
		palette                  = &app.palette,
		// Compact native chrome font size (12pt) so Linux menu bar titles stay crisp and tight.
		chrome_font              = {size = 12},
		// Use clean proportional sans-serif UI font (fontconfig sans-serif on Linux, SF Pro on macOS)
		// rather than overriding chat prose with Omarchy's monospace terminal font.
		follow_desktop_font      = false,
	}

	code := sdlhost.run(host_app, opts)

	// Cleanly stop SSO loopback listener, worker thread, and WebSocket before exit.
	stop_sso_loopback(app)
	sync.mutex_lock(&app.job_mu)
	app.stop_worker = true
	sync.cond_signal(&app.job_cond)
	sync.mutex_unlock(&app.job_mu)
	if app.worker_thr != nil {
		thread.join(app.worker_thr)
		thread.destroy(app.worker_thr)
	}
	if code != 0 {
		os.exit(code)
	}
}
