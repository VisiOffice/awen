package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

// Opens an external URL in the user's default system browser.
open_external_url :: proc(url: string) -> bool {
	if !strings.has_prefix(url, "https://") && !strings.has_prefix(url, "http://") {
		return false
	}
	when ODIN_OS == .Darwin {
		_, err := os.process_start({command = {"open", url}})
		return err == nil
	} else when ODIN_OS == .Windows {
		return open_external_url_windows(url)
	} else {
		_, err := os.process_start({command = {"xdg-open", url}})
		return err == nil
	}
}

set_status_banner :: proc(app: ^Desktop_App, format: string, args: ..any) {
	sync.mutex_lock(&app.job_mu)
	s := fmt.bprintf(app.status_buf[:], format, ..args)
	app.status_banner = s
	sync.mutex_unlock(&app.job_mu)
}

enqueue_job :: proc(app: ^Desktop_App, job: Net_Job) {
	owned := job
	if job.str1 != "" {
		owned.str1 = strings.clone(job.str1)
	}
	if job.str2 != "" {
		owned.str2 = strings.clone(job.str2)
	}
	if job.str3 != "" {
		owned.str3 = strings.clone(job.str3)
	}
	for i in 0 ..< min(job.att_count, MAX_PENDING_ATTACHMENTS) {
		if job.att_ids[i] != "" {
			owned.att_ids[i] = strings.clone(job.att_ids[i])
		}
	}
	owned.att_count = min(job.att_count, MAX_PENDING_ATTACHMENTS)
	sync.mutex_lock(&app.job_mu)
	append(&app.jobs, owned)
	sync.cond_signal(&app.job_cond)
	sync.mutex_unlock(&app.job_mu)
}

@(private = "file")
free_job :: proc(j: ^Net_Job) {
	if j.str1 != "" {
		delete(j.str1)
	}
	if j.str2 != "" {
		delete(j.str2)
	}
	if j.str3 != "" {
		delete(j.str3)
	}
	for i in 0 ..< min(j.att_count, MAX_PENDING_ATTACHMENTS) {
		if j.att_ids[i] != "" {
			delete(j.att_ids[i])
		}
	}
}

@(private = "file")
ws_on_status_cb :: proc(ud: rawptr, status: client.WS_Status) {
	app := (^Desktop_App)(ud)
	client.state_set_ws_status(&app.client_state, status)
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

@(private = "file")
ws_on_frame_cb :: proc(ud: rawptr, text: string) {
	app := (^Desktop_App)(ud)
	client.state_apply_ws_frame(&app.client_state, text)

	// Subscribe to newly created channels & refresh metadata if a new actor/channel joined.
	need_meta := false
	new_ch_ids: [dynamic]string
	defer delete(new_ch_ids)
	sync.mutex_lock(&app.client_state.mu)
	if app.client_state.pending_actors_refresh || app.client_state.pending_channels_refresh {
		need_meta = true
	}
	if strings.contains(text, `"channel.created"`) {
		new_ch_ids = make([dynamic]string, 0, len(app.client_state.channels))
		for ch in app.client_state.channels {
			append(&new_ch_ids, strings.clone(ch.id, context.temp_allocator))
		}
	}
	sync.mutex_unlock(&app.client_state.mu)

	if len(new_ch_ids) > 0 && sync.atomic_load(&app.ws_started) {
		client.ws_client_subscribe(&app.ws, new_ch_ids[:])
	}
	if need_meta {
		enqueue_job(app, {kind = .Sync_Workspace_Meta})
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

@(private = "file")
stop_ws_if_running :: proc(app: ^Desktop_App) {
	if sync.atomic_load(&app.ws_started) {
		sync.atomic_store(&app.ws_started, false)
		client.ws_client_stop(&app.ws)
	}
}

@(private = "file")
connect_and_load_workspace :: proc(app: ^Desktop_App, server_url, token, workspace_id: string, save_creds: bool, is_switch := false) {
	// Clone inputs before destroying app.api, since .Switch_Workspace passes app.api.base_url / app.api.token!
	srv_copy := strings.clone(server_url, context.temp_allocator)
	tok_copy := strings.clone(token, context.temp_allocator)
	ws_copy := strings.clone(workspace_id, context.temp_allocator)

	if is_switch {
		set_status_banner(app, "Switching workspace…")
	} else {
		set_status_banner(app, "Connecting to %s…", srv_copy)
	}
	sync.mutex_lock(&app.job_mu)
	app.connecting = true
	// #43/#44 Sidebar & Polish: loading skeleton flags
	app.loading_history = true
	if is_switch {
		app.switching_workspace = true
	}
	sync.mutex_unlock(&app.job_mu)
	_ = sdlhost.request_rebuild(app.rebuild_handle)

	stop_ws_if_running(app)
	client.api_client_destroy(&app.api)
	app.api = client.api_client_init(srv_copy, tok_copy, ws_copy)

	ws_id_loaded, ext_org_id, err := client.state_load_workspace_core(&app.client_state, &app.api, workspace_id = ws_copy)
	if err != "" {
		sync.mutex_lock(&app.job_mu)
		app.connecting = false
		// #43/#44 Sidebar & Polish
		app.loading_history = false
		app.switching_workspace = false
		if !is_switch {
			app.signed_in = false
		}
		sync.mutex_unlock(&app.job_mu)
		set_status_banner(app, is_switch ? "Workspace switch failed: %s" : "Sign-in failed: %s", err)
		_ = sdlhost.request_rebuild(app.rebuild_handle)
		return
	}

	if save_creds && tok_copy != "" {
		// Store device token securely in OS credential store (#351).
		_ = sdlhost.credential_set(CRED_SERVICE, CRED_ACCOUNT, tok_copy)
		_ = sdlhost.credential_set(CRED_SERVICE, CRED_SERVER_KEY, srv_copy)
	}

	// Pick default channel ("general" or first channel).
	first_ch := ""
	ws_id := ws_id_loaded
	ch_ids := make([dynamic]string, 0, 32, context.temp_allocator)
	sync.mutex_lock(&app.client_state.mu)
	if ws_id == "" {
		ws_id = strings.clone(app.client_state.active_workspace_id, context.temp_allocator)
	}
	for ch in app.client_state.channels {
		append(&ch_ids, strings.clone(ch.id, context.temp_allocator))
		if first_ch == "" || ch.name == "general" {
			first_ch = strings.clone(ch.id, context.temp_allocator)
		}
	}
	sync.mutex_unlock(&app.client_state.mu)

	if first_ch != "" {
		// Preferences Modal: honor Mark as Read preference on channel selection
		_ = client.state_select_channel(&app.client_state, &app.api, first_ch, mark_read = prefs_mark_read_immediately(app))
	}

	// Start live RFC 6455 WebSocket stream.
	client.ws_client_init(
		&app.ws,
		srv_copy,
		tok_copy,
		ws_id,
		app,
		ws_on_status_cb,
		ws_on_frame_cb,
	)
	if len(ch_ids) > 0 {
		client.ws_client_subscribe(&app.ws, ch_ids[:])
	}
	client.ws_client_start(&app.ws)
	sync.atomic_store(&app.ws_started, true)

	sync.mutex_lock(&app.job_mu)
	app.connecting = false
	app.signed_in = true
	app.signed_out_notice = false
	// #43/#44 Sidebar & Polish
	app.loading_history = false
	app.switching_workspace = false
	sync.mutex_unlock(&app.job_mu)
	set_status_banner(app, "")
	_ = sdlhost.request_rebuild(app.rebuild_handle)

	// Hydrate secondary workspace data (stars, presence, bookmarks, reminders, custom emoji,
	// notification prefs, accounts console URL) in the background after the workspace is live.
	enqueue_job(app, {kind = .Hydrate_Workspace_Extras, str1 = ws_id, str2 = ext_org_id})
}

// Clears this device's sign-in. notice = true when the session ended under us (a 401
// from the server), so the sign-in screen explains what happened.
sign_out_locally :: proc(app: ^Desktop_App, notice: bool) {
	clear_all_pending_attachments(app)
	clear_minted_agent_token(app)
	// #36 Admin Tabs & Custom Emoji
	admin_ext_reset_for_workspace(app)
	// #32 Channel Details
	ch_det_clear_state(app)
	// #59 Agents
	request_agents_ui_reset_for_workspace(app)
	stop_ws_if_running(app)
	_ = sdlhost.credential_delete(CRED_SERVICE, CRED_ACCOUNT)
	client.api_client_destroy(&app.api)
	_ = client.take_unauthorized() // the 401s that led here are handled
	sync.mutex_lock(&app.job_mu)
	app.signed_in = false
	app.connecting = false
	app.signed_out_notice = notice
	// #43/#44 Sidebar & Polish
	app.loading_history = false
	app.switching_workspace = false
	sync.mutex_unlock(&app.job_mu)
	set_status_banner(app, "You've been signed out" if notice else "Signed out")
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

// Called on the worker between jobs and on its 1 s idle tick.
@(private = "file")
check_session_still_valid :: proc(app: ^Desktop_App) {
	if !client.take_unauthorized() {
		return
	}
	sync.mutex_lock(&app.job_mu)
	signed_in := app.signed_in
	sync.mutex_unlock(&app.job_mu)
	if signed_in {
		sign_out_locally(app, notice = true)
	}
}

worker_main :: proc(data: rawptr) {
	app := (^Desktop_App)(data)
	for {
		sync.mutex_lock(&app.job_mu)
		for !app.stop_worker && len(app.jobs) == 0 {
			_ = sync.cond_wait_with_timeout(&app.job_cond, &app.job_mu, 1 * time.Second)
			if !app.stop_worker && len(app.jobs) == 0 && app.signed_in {
				sync.mutex_unlock(&app.job_mu)
				now_u := protocol.now_unix()
				typers_pruned := client.state_prune_expired_typers(&app.client_state, now_u)
				agents_pruned := client.state_prune_expired_agent_statuses(&app.client_state, now_u)
				if typers_pruned || agents_pruned {
					_ = sdlhost.request_rebuild(app.rebuild_handle)
				}
				check_session_still_valid(app)
				sync.mutex_lock(&app.job_mu)
			}
		}
		if app.stop_worker {
			sync.mutex_unlock(&app.job_mu)
			break
		}
		job := app.jobs[0]
		ordered_remove(&app.jobs, 0)
		sync.mutex_unlock(&app.job_mu)

		process_net_job(app, &job)
		free_job(&job)
		check_session_still_valid(app)
		free_all(context.temp_allocator)
	}
	stop_ws_if_running(app)
}

@(private = "file")
apply_local_reaction :: proc(st: ^client.Client_State, msg_id, emoji: string, add: bool) {
	if msg_id == "" || emoji == "" {
		return
	}
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	my_id := st.me.id
	if my_id == "" {
		return
	}
	if add {
		list, has := st.reactions_by_msg[msg_id]
		if !has {
			list = make([dynamic]protocol.Reaction)
		}
		dup := false
		for r in list {
			if r.actor_id == my_id && r.emoji == emoji {
				dup = true
				break
			}
		}
		if !dup {
			append(&list, protocol.Reaction{
				message_id = strings.clone(msg_id),
				actor_id   = strings.clone(my_id),
				emoji      = strings.clone(emoji),
				created_at = protocol.now_unix(),
			})
			if !has {
				st.reactions_by_msg[strings.clone(msg_id)] = list
			} else {
				st.reactions_by_msg[msg_id] = list
			}
			sync.atomic_add(&st.version, 1)
		}
	} else {
		if list, has := st.reactions_by_msg[msg_id]; has {
			for r, idx in list {
				if r.actor_id == my_id && r.emoji == emoji {
					ordered_remove(&list, idx)
					st.reactions_by_msg[msg_id] = list
					sync.atomic_add(&st.version, 1)
					break
				}
			}
		}
	}
}

@(private = "file")
process_net_job :: proc(app: ^Desktop_App, job: ^Net_Job) {
	switch job.kind {
	case .None:
		return

	case .Load_Saved_Creds:
		saved_url, uerr := sdlhost.credential_get(CRED_SERVICE, CRED_SERVER_KEY)
		defer sdlhost.credential_secret_destroy(&saved_url)
		saved_tok, terr := sdlhost.credential_get(CRED_SERVICE, CRED_ACCOUNT)
		defer sdlhost.credential_secret_destroy(&saved_tok)
		if terr == .None && len(saved_tok) > 0 {
			srv := saved_url if (uerr == .None && len(saved_url) > 0) else app.server_url
			if srv == "" {
				srv = "https://chat.visioffice.app"
			}
			connect_and_load_workspace(app, srv, saved_tok, app.initial_ws_id, save_creds = false)
		}

	case .Connect_Token:
		connect_and_load_workspace(app, job.str1, job.str2, job.str3, save_creds = job.flag)

	case .Exchange_Native_Code:
		set_status_banner(app, "Completing SSO sign-in…")
		_ = sdlhost.request_rebuild(app.rebuild_handle)
		tmp_api := client.api_client_init(job.str1, "")
		defer client.api_client_destroy(&tmp_api)
		res, err := client.api_exchange_native_code(&tmp_api, job.str2, platform = "desktop", label = "Awen Desktop")
		if err != "" || res.device_token == "" {
			set_status_banner(app, "SSO exchange failed: %s", err)
			_ = sdlhost.request_rebuild(app.rebuild_handle)
			return
		}
		ws_id := res.workspaces[0].id if len(res.workspaces) > 0 else ""
		connect_and_load_workspace(app, job.str1, res.device_token, ws_id, save_creds = true)

	case .Switch_Workspace:
		if job.str1 != "" {
			clear_all_pending_attachments(app)
			clear_minted_agent_token(app)
			// #36 Admin Tabs & Custom Emoji
			admin_ext_reset_for_workspace(app)
			// #32 Channel Details
			ch_det_clear_state(app)
			// #59 Agents
			agents_ui_reset_for_workspace(app)
			connect_and_load_workspace(app, app.api.base_url, app.api.token, job.str1, save_creds = false, is_switch = true)
		}

	case .Select_Channel:
		// #43/#44 Sidebar & Polish: mark history loading while channel messages fetch
		sync.mutex_lock(&app.job_mu)
		app.loading_history = true
		sync.mutex_unlock(&app.job_mu)
		// Preferences Modal: honor Mark as Read preference on channel selection
		err := client.state_select_channel(&app.client_state, &app.api, job.str1, mark_read = prefs_mark_read_immediately(app))
		sync.mutex_lock(&app.job_mu)
		app.loading_history = false
		sync.mutex_unlock(&app.job_mu)
		if err != "" {
			set_status_banner(app, "Failed to load channel: %s", err)
		} else {
			set_status_banner(app, "")
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Load_Older:
		added, err := client.state_prepend_older_messages(&app.client_state, &app.api, job.str1, limit = 50)
		if err != "" {
			set_status_banner(app, "Failed to load older messages: %s", err)
		} else if added > 0 {
			set_status_banner(app, "Loaded %d older messages", added)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Send_Message:
		att_slice: []string = nil
		if job.att_count > 0 {
			att_slice = job.att_ids[:job.att_count]
		}
		msg, err := client.api_post_message(&app.api, job.str1, job.str2, attachment_ids = att_slice)
		if err != "" {
			set_status_banner(app, "Send failed: %s", err)
		} else {
			// Optimistically ensure the message appears immediately even if WS lags.
			sync.mutex_lock(&app.client_state.mu)
			list, has := app.client_state.messages_by_channel[msg.channel_id]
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
					app.client_state.messages_by_channel[strings.clone(msg.channel_id)] = list
				} else {
					app.client_state.messages_by_channel[msg.channel_id] = list
				}
			}
			sync.mutex_unlock(&app.client_state.mu)
			set_status_banner(app, "")
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Edit_Message:
		msg, err := client.api_edit_message(&app.api, job.str2, job.str3)
		if err != "" {
			set_status_banner(app, "Edit failed: %s", err)
			if job.str1 != "" {
				_ = client.state_select_channel(&app.client_state, &app.api, job.str1)
			}
		} else {
			ch_id := msg.channel_id != "" ? msg.channel_id : job.str1
			sync.mutex_lock(&app.client_state.mu)
			if list, has := app.client_state.messages_by_channel[ch_id]; has {
				for &m in list {
					if m.id == job.str2 {
						m.body = msg.body
						m.edited_at = msg.edited_at
						if len(msg.unfurls) > 0 {
							m.unfurls = msg.unfurls
						}
						break
					}
				}
			}
			for _, tlist in app.client_state.thread_messages_by_root {
				for &tm in tlist {
					if tm.id == job.str2 {
						tm.body = msg.body
						tm.edited_at = msg.edited_at
						break
					}
				}
			}
			sync.mutex_unlock(&app.client_state.mu)
			set_status_banner(app, "")
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Delete_Message:
		err := client.api_delete_message(&app.api, job.str2)
		if err != "" {
			set_status_banner(app, "Delete failed: %s", err)
			if job.str1 != "" {
				_ = client.state_select_channel(&app.client_state, &app.api, job.str1)
			}
		} else {
			sync.mutex_lock(&app.client_state.mu)
			if list, has := app.client_state.messages_by_channel[job.str1]; has {
				for m, idx in list {
					if m.id == job.str2 {
						ordered_remove(&list, idx)
						app.client_state.messages_by_channel[job.str1] = list
						break
					}
				}
			}
			for _, &tlist in app.client_state.thread_messages_by_root {
				for tm, idx in tlist {
					if tm.id == job.str2 {
						ordered_remove(&tlist, idx)
						break
					}
				}
			}
			sync.mutex_unlock(&app.client_state.mu)
			set_status_banner(app, "Message deleted")
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Load_Thread:
		if err := client.state_load_thread(&app.client_state, &app.api, job.str1, job.str2); err != "" {
			set_status_banner(app, "Failed to load thread: %s", err)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Send_Thread_Reply:
		msg, err := client.api_post_message(
			&app.api,
			job.str1,
			job.str3,
			thread_root_id = job.str2,
			also_send_to_channel = false if job.flag2 else job.flag,
			internal = job.flag2,
		)
		if err != "" {
			set_status_banner(app, "Thread reply failed: %s", err)
		} else {
			sync.mutex_lock(&app.client_state.mu)
			tlist, has := app.client_state.thread_messages_by_root[job.str2]
			if !has {
				tlist = make([dynamic]protocol.Message)
			}
			dup := false
			for m in tlist {
				if m.id == msg.id {
					dup = true
					break
				}
			}
			if !dup {
				append(&tlist, msg)
				if !has {
					app.client_state.thread_messages_by_root[strings.clone(job.str2)] = tlist
				} else {
					app.client_state.thread_messages_by_root[job.str2] = tlist
				}
			}
			sync.mutex_unlock(&app.client_state.mu)
			set_status_banner(app, "")
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Toggle_Star:
		err: string
		if job.flag {
			err = client.api_star_channel(&app.api, job.str1)
		} else {
			err = client.api_unstar_channel(&app.api, job.str1)
		}
		if err == "" {
			sync.mutex_lock(&app.client_state.mu)
			if job.flag {
				app.client_state.starred_channel_ids[strings.clone(job.str1)] = true
			} else {
				delete_key(&app.client_state.starred_channel_ids, job.str1)
			}
			sync.mutex_unlock(&app.client_state.mu)
		} else {
			set_status_banner(app, "Star update failed: %s", err)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Pin_Message:
		err: string
		if job.flag {
			err = client.api_pin_message(&app.api, job.str1, job.str2)
		} else {
			err = client.api_unpin_message(&app.api, job.str1, job.str2)
		}
		if err == "" {
			if pins, perr := client.api_list_channel_pins(&app.api, job.str1); perr == "" {
				sync.mutex_lock(&app.client_state.mu)
				plist := make([dynamic]protocol.Pinned_Item, 0, len(pins))
				for p in pins {
					append(&plist, p)
				}
				if old, had := app.client_state.pins_by_channel[job.str1]; had {
					delete(old)
					app.client_state.pins_by_channel[job.str1] = plist
				} else {
					app.client_state.pins_by_channel[strings.clone(job.str1)] = plist
				}
				sync.mutex_unlock(&app.client_state.mu)
			}
			set_status_banner(app, job.flag ? "Pinned message" : "Unpinned message")
		} else {
			set_status_banner(app, "Pin failed: %s", err)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Bookmark_Message:
		err: string
		if job.flag {
			err = client.api_add_bookmark(&app.api, job.str1)
		} else {
			err = client.api_remove_bookmark(&app.api, job.str1)
		}
		if err == "" {
			sync.mutex_lock(&app.client_state.mu)
			if job.flag {
				app.client_state.bookmarked_message_ids[strings.clone(job.str1)] = true
			} else {
				delete_key(&app.client_state.bookmarked_message_ids, job.str1)
			}
			sync.mutex_unlock(&app.client_state.mu)
			set_status_banner(app, job.flag ? "Saved for Later" : "Removed from Later")
		} else {
			set_status_banner(app, "Bookmark failed: %s", err)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Toggle_Reaction:
		// Optimistically apply reaction locally so toggles feel instantaneous before WS echo.
		apply_local_reaction(&app.client_state, job.str1, job.str2, job.flag)
		_ = sdlhost.request_rebuild(app.rebuild_handle)

		err: string
		if job.flag {
			err = client.api_add_reaction(&app.api, job.str1, job.str2)
		} else {
			err = client.api_remove_reaction(&app.api, job.str1, job.str2)
		}
		if err != "" {
			// Revert optimistic update if the server rejected the toggle.
			apply_local_reaction(&app.client_state, job.str1, job.str2, !job.flag)
			set_status_banner(app, "Reaction failed: %s", err)
			_ = sdlhost.request_rebuild(app.rebuild_handle)
		}

	case .Run_Search:
		ws_id := app.api.workspace_id
		hits, err := client.api_search(&app.api, ws_id, job.str1)
		if err != "" {
			set_status_banner(app, "Search failed: %s", err)
		} else {
			sync.mutex_lock(&app.search_mu)
			clear(&app.search_hits)
			for h in hits {
				append(&app.search_hits, h)
			}
			sync.mutex_unlock(&app.search_mu)
			set_status_banner(app, "%d search result(s)", len(hits))
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Load_Threads_List:
		if items, err := client.api_list_threads(&app.api, app.api.workspace_id, 30); err == "" {
			sync.mutex_lock(&app.client_state.mu)
			clear(&app.client_state.threads)
			for t in items {
				append(&app.client_state.threads, t)
			}
			sync.mutex_unlock(&app.client_state.mu)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Load_Activity_List:
		if items, err := client.api_list_activity(&app.api, app.api.workspace_id, 40); err == "" {
			sync.mutex_lock(&app.client_state.mu)
			clear(&app.client_state.activity)
			for a in items {
				append(&app.client_state.activity, a)
			}
			sync.mutex_unlock(&app.client_state.mu)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Load_Bookmarks_List:
		if items, err := client.api_list_bookmarks(&app.api); err == "" {
			sync.mutex_lock(&app.client_state.mu)
			clear(&app.client_state.bookmarks)
			clear(&app.client_state.bookmarked_message_ids)
			for b in items {
				append(&app.client_state.bookmarks, b)
				app.client_state.bookmarked_message_ids[b.message_id] = true
			}
			sync.mutex_unlock(&app.client_state.mu)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Update_Status:
		actor, err := client.api_update_my_status(&app.api, job.str1, job.str2)
		if err != "" {
			set_status_banner(app, "Status update failed: %s", err)
		} else {
			sync.mutex_lock(&app.client_state.mu)
			app.client_state.me.status_text = actor.status_text
			app.client_state.me.status_emoji = actor.status_emoji
			sync.mutex_unlock(&app.client_state.mu)
			set_status_banner(app, job.str1 == "" ? "Status cleared" : "Status updated")
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Set_DND:
		// #33 Status & Reminders: flag=true uses job.num as exact dnd_until unix ts; flag=false uses minutes.
		actor, err := client.api_set_dnd(
			&app.api,
			minutes   = 0 if job.flag else int(job.num),
			dnd_until = job.num if job.flag else 0,
		)
		if err != "" {
			set_status_banner(app, "DND update failed: %s", err)
		} else {
			sync.mutex_lock(&app.client_state.mu)
			app.client_state.dnd_until = actor.dnd_until
			app.client_state.me.dnd_until = actor.dnd_until
			sync.mutex_unlock(&app.client_state.mu)
			set_status_banner(app, job.num > 0 ? "Do Not Disturb enabled" : "Do Not Disturb cleared")
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Set_Notif_Level:
		if err := client.api_set_channel_notification_level(&app.api, job.str1, job.str2); err == "" {
			sync.mutex_lock(&app.client_state.mu)
			if job.str1 in app.client_state.notif_level_by_channel {
				app.client_state.notif_level_by_channel[job.str1] = strings.clone(job.str2)
			} else {
				app.client_state.notif_level_by_channel[strings.clone(job.str1)] = strings.clone(job.str2)
			}
			sync.mutex_unlock(&app.client_state.mu)
			set_status_banner(app, "Channel notifications: %s", job.str2)
		} else {
			set_status_banner(app, "Notification update failed: %s", err)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Open_DM_By_Handle:
		target_id := ""
		q := strings.to_lower(strings.trim_left(job.str1, "@"), context.temp_allocator)
		sync.mutex_lock(&app.client_state.mu)
		for a in app.client_state.actors {
			if strings.to_lower(a.handle, context.temp_allocator) == q {
				target_id = strings.clone(a.id, context.temp_allocator)
				break
			}
		}
		sync.mutex_unlock(&app.client_state.mu)
		if target_id == "" {
			set_status_banner(app, "No workspace member @%s found", q)
			_ = sdlhost.request_rebuild(app.rebuild_handle)
			return
		}
		ch, err := client.api_create_or_get_dm(&app.api, app.api.workspace_id, {target_id})
		if err != "" {
			set_status_banner(app, "DM failed: %s", err)
		} else {
			sync.mutex_lock(&app.client_state.mu)
			exists := false
			for existing in app.client_state.channels {
				if existing.id == ch.id {
					exists = true
					break
				}
			}
			if !exists {
				append(&app.client_state.channels, ch)
			}
			sync.mutex_unlock(&app.client_state.mu)
			if sync.atomic_load(&app.ws_started) {
				client.ws_client_subscribe(&app.ws, {ch.id})
			}
			_ = client.state_select_channel(&app.client_state, &app.api, ch.id)
			if job.str2 != "" {
				_, _ = client.api_post_message(&app.api, ch.id, job.str2)
			}
			set_status_banner(app, "")
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Create_DM:
		raw_parts := strings.split(job.str1, ",", context.temp_allocator)
		ids := make([dynamic]string, 0, len(raw_parts), context.temp_allocator)
		for p in raw_parts {
			trimmed := strings.trim_space(p)
			if trimmed != "" {
				append(&ids, trimmed)
			}
		}
		if len(ids) == 0 {
			return
		}
		ch, err := client.api_create_or_get_dm(&app.api, app.api.workspace_id, ids[:])
		if err != "" {
			set_status_banner(app, "DM failed: %s", err)
		} else {
			sync.mutex_lock(&app.client_state.mu)
			exists := false
			for existing in app.client_state.channels {
				if existing.id == ch.id {
					exists = true
					break
				}
			}
			if !exists {
				append(&app.client_state.channels, ch)
			}
			sync.mutex_unlock(&app.client_state.mu)
			if sync.atomic_load(&app.ws_started) {
				client.ws_client_subscribe(&app.ws, {ch.id})
			}
			_ = client.state_select_channel(&app.client_state, &app.api, ch.id)
			set_status_banner(app, "")
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Start_Jam:
		res, err := client.api_start_or_join_jam(&app.api, job.str1, title = job.str2)
		if err != "" {
			set_status_banner(app, "Sync failed: %s", err)
		} else {
			ws_slug := ""
			ch_name := job.str1
			me_id := ""
			me_name := "You"
			sync.mutex_lock(&app.client_state.mu)
			app.client_state.active_jam_by_channel[strings.clone(job.str1)] = res.jam
			for w in app.client_state.workspaces {
				if w.id == app.client_state.active_workspace_id {
					ws_slug = w.slug
					break
				}
			}
			for ch in app.client_state.channels {
				if ch.id == job.str1 {
					ch_name = ch.name
					break
				}
			}
			if app.client_state.has_me {
				me_id = app.client_state.me.id
				me_name = app.client_state.me.display_name if app.client_state.me.display_name != "" else app.client_state.me.handle
			}
			sync.mutex_unlock(&app.client_state.mu)

			web_url := fmt.tprintf("%s/%s/c/%s?jam=%s", app.api.base_url, ws_slug, job.str1, res.jam.id)
			sync_media_join(
				app,
				res.jam.id,
				job.str1,
				ch_name,
				res.jam.title,
				res.jam.started_by,
				res.livekit_url,
				res.token,
				web_url,
				me_id,
				me_name,
			)
			app.right_panel = .Sync

			// Load any existing transcript entries for this Sync.
			if trs, terr := client.api_list_jam_transcripts(&app.api, res.jam.id, context.temp_allocator); terr == "" {
				client.state_set_jam_transcripts(&app.client_state, res.jam.id, trs)
			}

			if app.sync_session.native_available {
				set_status_banner(app, "Joined native Sync in #%s", ch_name)
			} else {
				set_status_banner(app, "Sync panel open in #%s (click Browser ↗ for web media or build libawen_livekit)", ch_name)
			}
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Load_Jam_Transcripts:
		if job.str1 != "" {
			if trs, err := client.api_list_jam_transcripts(&app.api, job.str1, context.temp_allocator); err == "" {
				client.state_set_jam_transcripts(&app.client_state, job.str1, trs)
			}
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Post_Jam_Transcript:
		if job.str1 != "" && strings.trim_space(job.str2) != "" {
			me_id := ""
			me_label := "You"
			sync.mutex_lock(&app.client_state.mu)
			if app.client_state.has_me {
				me_id = app.client_state.me.id
				me_label = app.client_state.me.display_name if app.client_state.me.display_name != "" else app.client_state.me.handle
			}
			sync.mutex_unlock(&app.client_state.mu)
			tr, err := client.api_post_jam_transcript(&app.api, job.str1, job.str2, me_label, me_id, job.num, job.num, context.temp_allocator)
			if err != "" {
				set_status_banner(app, "Transcript note failed: %s", err)
			} else {
				client.state_append_jam_transcript(&app.client_state, tr)
				set_status_banner(app, "Added note to Sync transcript")
			}
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Leave_Jam:
		jam_id := ""
		jam_ch_id := ""
		sync.mutex_lock(&app.client_state.mu)
		if j, ok := app.client_state.active_jam_by_channel[job.str1]; ok && j.id != "" {
			jam_id = strings.clone(j.id, context.temp_allocator)
			jam_ch_id = strings.clone(job.str1, context.temp_allocator)
		} else {
			for ch_key, j in app.client_state.active_jam_by_channel {
				if j.id != "" {
					jam_id = strings.clone(j.id, context.temp_allocator)
					jam_ch_id = strings.clone(ch_key, context.temp_allocator)
					break
				}
			}
		}
		sync.mutex_unlock(&app.client_state.mu)

		if jam_id == "" && job.str1 != "" {
			if active_res, aerr := client.api_get_active_jam(&app.api, job.str1, context.temp_allocator); aerr == "" && active_res.active && active_res.jam.id != "" {
				jam_id = active_res.jam.id
				jam_ch_id = job.str1
			}
		}
		if jam_id == "" {
			set_status_banner(app, "You are not currently in a Sync")
		} else {
			_, err := client.api_leave_jam(&app.api, jam_id, context.temp_allocator)
			sync.mutex_lock(&app.client_state.mu)
			delete_key(&app.client_state.active_jam_by_channel, jam_ch_id)
			sync.mutex_unlock(&app.client_state.mu)
			if err != "" {
				set_status_banner(app, "Left Sync locally (server: %s)", err)
			} else {
				set_status_banner(app, "Left active Sync")
			}
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Create_Channel:
		ch, err := client.api_create_channel(&app.api, app.api.workspace_id, job.str1, job.str2, job.str3)
		if err != "" {
			set_status_banner(app, "Create channel failed: %s", err)
		} else {
			sync.mutex_lock(&app.client_state.mu)
			exists := false
			for existing in app.client_state.channels {
				if existing.id == ch.id {
					exists = true
					break
				}
			}
			if !exists {
				append(&app.client_state.channels, ch)
			}
			sync.mutex_unlock(&app.client_state.mu)
			if sync.atomic_load(&app.ws_started) {
				client.ws_client_subscribe(&app.ws, {ch.id})
			}
			_ = client.state_select_channel(&app.client_state, &app.api, ch.id)
			set_status_banner(app, "Created %s channel #%s", ch.kind, ch.name)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Update_Channel_Topic:
		ch, err := client.api_update_channel(&app.api, job.str1, topic = job.str2)
		if err != "" {
			set_status_banner(app, "Topic update failed: %s", err)
		} else {
			sync.mutex_lock(&app.client_state.mu)
			for &existing in app.client_state.channels {
				if existing.id == ch.id {
					existing.topic = ch.topic
					break
				}
			}
			sync.mutex_unlock(&app.client_state.mu)
			if ch.topic != "" {
				set_status_banner(app, "Updated topic for #%s", ch.name)
			} else {
				set_status_banner(app, "Cleared topic for #%s", ch.name)
			}
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Rename_Channel:
		ch, err := client.api_update_channel(&app.api, job.str1, name = job.str2)
		if err != "" {
			set_status_banner(app, "Rename failed: %s", err)
		} else {
			sync.mutex_lock(&app.client_state.mu)
			for &existing in app.client_state.channels {
				if existing.id == ch.id {
					existing.name = ch.name
					break
				}
			}
			sync.mutex_unlock(&app.client_state.mu)
			set_status_banner(app, "Renamed channel to #%s", ch.name)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Archive_Channel:
		ch, err := client.api_update_channel(&app.api, job.str1, archived = true)
		if err != "" {
			set_status_banner(app, "Archive failed: %s", err)
		} else {
			fallback_id := ""
			sync.mutex_lock(&app.client_state.mu)
			for existing, idx in app.client_state.channels {
				if existing.id == ch.id {
					ordered_remove(&app.client_state.channels, idx)
					break
				}
			}
			if app.client_state.active_channel_id == ch.id || app.client_state.active_channel_id == "" {
				for rem in app.client_state.channels {
					if fallback_id == "" || rem.name == "general" {
						fallback_id = strings.clone(rem.id, context.temp_allocator)
					}
				}
				if fallback_id == "" {
					app.client_state.active_channel_id = ""
				}
			}
			sync.mutex_unlock(&app.client_state.mu)
			if fallback_id != "" {
				_ = client.state_select_channel(&app.client_state, &app.api, fallback_id)
			}
			// #32 Channel Details
			ch_det_record_archived(app, ch.id, ch.name)
			set_status_banner(app, "Archived #%s", ch.name)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	// #32 Channel Details
	case .Update_Channel_Details:
		worker_update_channel_details(app, job)

	case .Unarchive_Channel:
		if job.str2 == "" {
			ch_det_worker_unarchive_channel(app, job.str1)
		} else {
			worker_unarchive_channel(app, job.str1, job.str2)
		}

	case .Load_Channel_Members:
		worker_load_channel_members(app, job.str1)

	case .Add_Channel_Member:
		worker_add_channel_member(app, job.str1, job.str2, job.str3)

	case .Remove_Channel_Member:
		worker_remove_channel_member(app, job.str1, job.str2, job.str3)

	case .Create_Reminder:
		// #33 Status & Reminders: flag=true treats job.num as exact unix timestamp; flag=false treats as relative seconds.
		now_ts := protocol.now_unix()
		remind_at := job.num if job.flag else (now_ts + job.num)
		rem, err := client.api_create_reminder(&app.api, job.str1, job.str2, remind_at)
		if err != "" {
			set_status_banner(app, "Reminder failed: %s", err)
		} else {
			sync.mutex_lock(&app.client_state.mu)
			upsert_reminder_sorted(&app.client_state.reminders, rem)
			sync.mutex_unlock(&app.client_state.mu)
			due_buf: [48]u8
			due_label := format_reminder_due(due_buf[:], rem.remind_at, now_ts)
			set_status_banner(app, "Reminder set (%s): %s", due_label, rem.text)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	// #33 Status & Reminders
	case .Load_Reminders_List:
		if items, err := client.api_list_reminders(&app.api); err == "" {
			sync.mutex_lock(&app.client_state.mu)
			clear(&app.client_state.reminders)
			for r in items {
				append(&app.client_state.reminders, r)
			}
			sync.mutex_unlock(&app.client_state.mu)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Delete_Reminder:
		err := client.api_delete_reminder(&app.api, job.str1)
		if err != "" {
			set_status_banner(app, "Dismiss reminder failed: %s", err)
		} else {
			sync.mutex_lock(&app.client_state.mu)
			for existing, idx in app.client_state.reminders {
				if existing.id == job.str1 {
					ordered_remove(&app.client_state.reminders, idx)
					break
				}
			}
			sync.mutex_unlock(&app.client_state.mu)
			set_status_banner(app, "Reminder dismissed")
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Create_Agent:
		res, err := client.api_create_agent(&app.api, app.api.workspace_id, job.str1, job.str2)
		sync.mutex_lock(&app.job_mu)
		app.agent_spawning = false
		sync.mutex_unlock(&app.job_mu)
		if err != "" {
			set_status_banner(app, "Agent spawn failed: %s", err)
		} else {
			sync.mutex_lock(&app.client_state.mu)
			exists := false
			for existing in app.client_state.actors {
				if existing.id == res.actor.id {
					exists = true
					break
				}
			}
			if !exists {
				append(&app.client_state.actors, res.actor)
			}
			sync.mutex_unlock(&app.client_state.mu)

			// Store the one-time bearer token strictly in memory for the UI card (never log).
			sync.mutex_lock(&app.job_mu)
			for i in 0 ..< len(app.minted_agent_token_buf) {
				app.minted_agent_token_buf[i] = 0
			}
			tn := min(len(res.token), len(app.minted_agent_token_buf))
			copy(app.minted_agent_token_buf[:tn], res.token[:tn])
			app.minted_agent_token = string(app.minted_agent_token_buf[:tn])
			hn := min(len(res.actor.handle), len(app.minted_agent_handle_buf))
			copy(app.minted_agent_handle_buf[:hn], res.actor.handle[:hn])
			app.minted_agent_handle = string(app.minted_agent_handle_buf[:hn])
			app.minted_token_copied = false
			sync.mutex_unlock(&app.job_mu)

			set_status_banner(app, "Spawned AI agent @%s", res.actor.handle)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Revoke_Actor:
		revoked_ids, err := client.api_revoke_actor(&app.api, app.api.workspace_id, job.str1)
		if err != "" {
			set_status_banner(app, "Revoke failed: %s", err)
		} else {
			sync.mutex_lock(&app.client_state.mu)
			for &a in app.client_state.actors {
				matched := a.id == job.str1
				if !matched {
					for rid in revoked_ids {
						if a.id == rid {
							matched = true
							break
						}
					}
				}
				if matched {
					a.status = "revoked"
					delete_key(&app.client_state.online_actor_ids, a.id)
					client.state_clear_revoked_agent_locked(&app.client_state, a.id)
				}
			}
			client.state_clear_revoked_agent_locked(&app.client_state, job.str1)
			for rid in revoked_ids {
				client.state_clear_revoked_agent_locked(&app.client_state, rid)
			}
			sync.mutex_unlock(&app.client_state.mu)
			if job.str2 != "" {
				set_status_banner(app, "Revoked agent @%s", job.str2)
			} else {
				set_status_banner(app, "Agent revoked")
			}
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Rename_Workspace:
		ws, err := client.api_rename_workspace(&app.api, job.str1, job.str2)
		sync.mutex_lock(&app.job_mu)
		app.ws_renaming = false
		sync.mutex_unlock(&app.job_mu)
		if err != "" {
			set_status_banner(app, "Rename failed: %s", err)
		} else {
			sync.mutex_lock(&app.client_state.mu)
			for &existing in app.client_state.workspaces {
				if existing.id == ws.id {
					existing.name = ws.name
					break
				}
			}
			sync.mutex_unlock(&app.client_state.mu)
			set_status_banner(app, "Workspace renamed to %s", ws.name)
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Sync_Workspace_Meta:
		ws_id := app.api.workspace_id
		if ws_id == "" {
			return
		}
		sync.mutex_lock(&app.client_state.mu)
		need_actors := app.client_state.pending_actors_refresh
		need_channels := app.client_state.pending_channels_refresh
		app.client_state.pending_actors_refresh = false
		app.client_state.pending_channels_refresh = false
		sync.mutex_unlock(&app.client_state.mu)

		if need_actors {
			if actors, err := client.api_list_actors(&app.api, ws_id); err == "" {
				sync.mutex_lock(&app.client_state.mu)
				clear(&app.client_state.actors)
				for a in actors {
					append(&app.client_state.actors, a)
				}
				sync.mutex_unlock(&app.client_state.mu)
			}
		}
		if need_channels {
			if channels, err := client.api_list_channels(&app.api, ws_id); err == "" {
				ch_ids := make([dynamic]string, 0, len(channels), context.temp_allocator)
				sync.mutex_lock(&app.client_state.mu)
				clear(&app.client_state.channels)
				for ch in channels {
					append(&app.client_state.channels, ch)
					append(&ch_ids, strings.clone(ch.id, context.temp_allocator))
				}
				sync.mutex_unlock(&app.client_state.mu)
				if len(ch_ids) > 0 && sync.atomic_load(&app.ws_started) {
					client.ws_client_subscribe(&app.ws, ch_ids[:])
				}
			}
		}
		_ = sdlhost.request_rebuild(app.rebuild_handle)

	case .Upload_File:
		att_upload_file_worker(app, job.str1, job.str2)

	case .Fetch_Image:
		att_fetch_image_worker(app, job.str1, job.str2, job.str3, u64(job.num))

	case .Open_Attachment:
		att_open_attachment_worker(app, job.str1)

	case .Fetch_Avatar:
		avatar_fetch_worker(app, job.str1, u64(job.num))
	case .Upload_Avatar:
		worker_upload_avatar(app, job.str1)
	case .Remove_Avatar:
		worker_remove_avatar(app)

	// #35 Formatting, Block Markdown & Hotkeys
	case .Mark_All_Read:
		worker_mark_all_read(app, job.str1)

	case .Sign_Out:
		// Sign out on the server (revokes this device's token), then at Accounts in the
		// browser, which ends the Accounts session and signs the other apps out too.
		signout_url := ""
		if app.signed_in {
			url, _ := client.api_logout(&app.api, context.temp_allocator)
			signout_url = url
		}
		sign_out_locally(app, notice = false)
		if signout_url != "" {
			open_external_url(signout_url)
		}

	// #36 Admin Tabs & Custom Emoji
	case .Load_Archived_Channels:
		worker_load_archived_channels(app)
	case .Load_Audit_Logs:
		worker_load_audit_logs(app)
	case .Upload_Custom_Emoji:
		worker_upload_custom_emoji(app, job.str1, job.str2)
	case .Delete_Custom_Emoji:
		worker_delete_custom_emoji(app, job.str1)
	// #34 Search, Schedule, Forward & Drafts
	case .Load_Scheduled_List:
		worker_load_scheduled_list(app)
	case .Schedule_Message:
		worker_schedule_message(app, job.str1, job.str2, job.num)
	case .Cancel_Scheduled_Message:
		worker_cancel_scheduled_message(app, job.str1)
	case .Forward_Message:
		worker_forward_message(app, job.str1, job.str2, job.str3)
	case .Hydrate_Workspace_Extras:
		client.state_hydrate_workspace_extras(&app.client_state, &app.api, job.str1, job.str2)
		_ = sdlhost.request_rebuild(app.rebuild_handle)
	// #59 Agents
	case .Create_Agent_Full:
		worker_create_agent_full(app, job)
	case .Load_Agent_Profile:
		worker_load_agent_profile(app, job.str1)
	case .Update_Agent_Profile:
		worker_update_agent_profile(app, job)
	case .Send_Agent_Draft:
		worker_send_agent_draft(app, job)
	case .Discard_Agent_Draft:
		worker_discard_agent_draft(app, job)
	case .Accept_Agent_Suggestion:
		worker_accept_agent_suggestion(app, job)
	case .Dismiss_Agent_Suggestion:
		worker_dismiss_agent_suggestion(app, job)
	case .Load_Agent_Automations:
		worker_load_agent_automations(app, job.str1)
	case .Create_Agent_Automation:
		worker_create_agent_automation(app, job)
	case .Update_Agent_Automation:
		worker_update_agent_automation(app, job)
	case .Delete_Agent_Automation:
		worker_delete_agent_automation(app, job.str1)
	case .Run_Agent_Automation:
		worker_run_agent_automation(app, job.str1)
	}
}
