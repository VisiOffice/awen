package main

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

import "awen:client"
import "awen:protocol"

// Copies UTF-8 text to the OS clipboard via SDL3 (never logs secret text).
set_clipboard_text :: proc(text: string) -> bool {
	if len(text) == 0 || strings.index_byte(text, 0) >= 0 {
		return false
	}
	cstr, err := strings.clone_to_cstring(text, context.temp_allocator)
	if err != nil {
		return false
	}
	return sdl.SetClipboardText(cstr)
}

@(private = "file")
admin_copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	copy(dst[:n], src[:n])
	return string(dst[:n])
}

// Securely wipes and clears the one-time minted AI agent token from memory.
clear_minted_agent_token :: proc(app: ^Desktop_App) {
	sync.mutex_lock(&app.job_mu)
	for i in 0 ..< len(app.minted_agent_token_buf) {
		app.minted_agent_token_buf[i] = 0
	}
	app.minted_agent_token = ""
	app.minted_agent_handle = ""
	app.minted_token_copied = false
	sync.mutex_unlock(&app.job_mu)
}

// Formats a bearer token into a compact single-line preview (`prefix…suffix`)
// so it never overflows or clips in the 344pt right panel.
format_token_preview :: proc(buf: []u8, tok: string) -> string {
	if len(tok) <= 28 {
		return admin_copy_into(buf, tok)
	}
	head := tok[:16]
	tail := tok[len(tok) - 8:]
	return fmt.bprintf(buf, "%s…%s", head, tail)
}

// Matches Web RBAC parity (`apps/web/src/App.tsx`): human owners/admins (or
// standalone local workspaces with an empty role) can administer workspace settings.
is_workspace_admin_for :: proc(me: protocol.Actor, has_me: bool, ws: protocol.Workspace) -> bool {
	if !has_me || me.kind != "human" {
		return false
	}
	return ws.role == "owner" || ws.role == "admin" || ws.role == ""
}

// Normalizes user-entered channel names for Create Channel.
sanitize_channel_name_input :: proc(raw: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(raw)
	trimmed = strings.trim_left(trimmed, "#")
	trimmed = strings.trim_space(trimmed)
	if len(trimmed) == 0 {
		return ""
	}
	b := strings.builder_make(0, len(trimmed), allocator)
	prev_dash := false
	for i := 0; i < len(trimmed); i += 1 {
		ch := trimmed[i]
		if ch >= 'A' && ch <= 'Z' {
			ch = ch + ('a' - 'A')
		}
		if (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-' {
			strings.write_byte(&b, ch)
			prev_dash = (ch == '-')
		} else if ch == ' ' || ch == '\t' {
			if !prev_dash && strings.builder_len(b) > 0 {
				strings.write_byte(&b, '-')
				prev_dash = true
			}
		}
	}
	out := strings.trim(strings.to_string(b), "-")
	return out
}

sync_ws_rename_field :: proc(app: ^Desktop_App, force := false) {
	sync.mutex_lock(&app.client_state.mu)
	ws_id := app.client_state.active_workspace_id
	ws_name := ""
	for w in app.client_state.workspaces {
		if w.id == ws_id {
			ws_name = w.name
			break
		}
	}
	ws_id_tmp := strings.clone(ws_id, context.temp_allocator)
	ws_name_tmp := strings.clone(ws_name, context.temp_allocator)
	sync.mutex_unlock(&app.client_state.mu)

	if force || ws_id_tmp != app.ws_rename_synced_id || ws_name_tmp != app.ws_rename_synced_name {
		app.ws_rename_synced_id = admin_copy_into(app.ws_rename_synced_id_buf[:], ws_id_tmp)
		app.ws_rename_synced_name = admin_copy_into(app.ws_rename_synced_name_buf[:], ws_name_tmp)
		app.ws_rename_text = admin_copy_into(app.ws_rename_buf[:], ws_name_tmp)
	}
}

open_admin_panel :: proc(app: ^Desktop_App, tab: Admin_Tab = .Agents) {
	app.ws_picker_open = false
	app.emoji_picker_open = false
	app.emoji_picker_msg_id = ""
	app.right_panel = .Admin
	app.admin_tab = tab
	if tab == .Settings {
		sync_ws_rename_field(app, force = true)
	}
	// #36 Admin Tabs & Custom Emoji
	if tab == .Archived || tab == .Audit {
		request_admin_tab_data(app, tab)
	}
}

open_new_channel_panel :: proc(app: ^Desktop_App) {
	app.ws_picker_open = false
	app.emoji_picker_open = false
	app.emoji_picker_msg_id = ""
	app.right_panel = .New_Channel
	app.new_ch_name_text = admin_copy_into(app.new_ch_name_buf[:], "")
	app.new_ch_topic_text = admin_copy_into(app.new_ch_topic_buf[:], "")
	app.new_ch_private = false
}

open_new_dm_panel :: proc(app: ^Desktop_App) {
	app.ws_picker_open = false
	app.emoji_picker_open = false
	app.emoji_picker_msg_id = ""
	app.right_panel = .New_DM
	app.new_dm_filter_text = admin_copy_into(app.new_dm_filter_buf[:], "")
	app.new_dm_selected_count = 0
}

// Opens the VisiOffice Accounts Console URL in the system browser when connected
// to VisiOffice Cloud; for standalone local servers, either opens Settings with
// a local-mode hint (from dropdown/palette) or opens accounts.visioffice.app if
// explicitly invoked from the Settings button.
open_people_and_invites :: proc(app: ^Desktop_App, allow_cloud_fallback := false) {
	app.ws_picker_open = false
	sync.mutex_lock(&app.client_state.mu)
	acc_url := strings.clone(app.client_state.accounts_console_url, context.temp_allocator)
	sync.mutex_unlock(&app.client_state.mu)

	if acc_url != "" {
		admin_url := fmt.tprintf("%s/admin", strings.trim_right(acc_url, "/"))
		open_external_url(admin_url)
		set_status_banner(app, "Opened People & Invites (%s)", admin_url)
		return
	}
	if allow_cloud_fallback {
		open_external_url("https://accounts.visioffice.app")
		set_status_banner(app, "Opened accounts.visioffice.app (local server manages members locally)")
		return
	}
	open_admin_panel(app, .Settings)
	set_status_banner(app, "Local standalone server — cloud invites use accounts.visioffice.app")
}

// Account settings live on accounts.visioffice.app; Awen has none of its own.
open_account_settings :: proc(app: ^Desktop_App) {
	sync.mutex_lock(&app.client_state.mu)
	acc_url := strings.clone(app.client_state.accounts_console_url, context.temp_allocator)
	sync.mutex_unlock(&app.client_state.mu)
	if acc_url == "" {
		set_status_banner(app, "This server manages accounts itself (local mode)")
		return
	}
	settings_url := fmt.tprintf("%s/settings", strings.trim_right(acc_url, "/"))
	open_external_url(settings_url)
	set_status_banner(app, "Opened Account settings (%s)", settings_url)
}

new_dm_is_selected :: proc(app: ^Desktop_App, actor_id: string) -> bool {
	for i in 0 ..< app.new_dm_selected_count {
		if string(app.new_dm_selected_ids[i][:app.new_dm_selected_lens[i]]) == actor_id {
			return true
		}
	}
	return false
}

new_dm_toggle_selected :: proc(app: ^Desktop_App, actor_id: string) -> bool {
	if actor_id == "" {
		return false
	}
	for i in 0 ..< app.new_dm_selected_count {
		if string(app.new_dm_selected_ids[i][:app.new_dm_selected_lens[i]]) == actor_id {
			for j := i; j + 1 < app.new_dm_selected_count; j += 1 {
				app.new_dm_selected_ids[j] = app.new_dm_selected_ids[j + 1]
				app.new_dm_selected_lens[j] = app.new_dm_selected_lens[j + 1]
			}
			app.new_dm_selected_count -= 1
			return true
		}
	}
	if app.new_dm_selected_count >= MAX_NEW_DM_SELECT {
		return false
	}
	slot := app.new_dm_selected_count
	n := min(len(actor_id), len(app.new_dm_selected_ids[slot]))
	copy(app.new_dm_selected_ids[slot][:n], actor_id[:n])
	app.new_dm_selected_lens[slot] = n
	app.new_dm_selected_count += 1
	return true
}

new_dm_clear_selected :: proc(app: ^Desktop_App) {
	app.new_dm_selected_count = 0
}

submit_spawn_agent :: proc(app: ^Desktop_App) -> bool {
	if app.right_panel == .Spawn_Agent {
		return submit_spawn_agent_full(app)
	}
	sync.mutex_lock(&app.client_state.mu)
	is_human := !app.client_state.has_me || app.client_state.me.kind == "human"
	sync.mutex_unlock(&app.client_state.mu)
	if !is_human {
		set_status_banner(app, "Only human workspace members can spawn AI agents")
		return true
	}

	raw_handle := strings.trim_left(strings.trim_space(app.agent_handle_text), "@")
	handle, _, ok := client.parse_agent_args(raw_handle, context.temp_allocator)
	if !ok || handle == "" {
		set_status_banner(app, "Enter a valid agent handle (e.g. codex-bot)")
		return true
	}
	display := strings.trim_space(app.agent_name_text)
	if display == "" {
		display = handle
	}

	sync.mutex_lock(&app.job_mu)
	app.agent_spawning = true
	sync.mutex_unlock(&app.job_mu)
	enqueue_job(app, {kind = .Create_Agent, str1 = handle, str2 = display})
	app.agent_handle_text = admin_copy_into(app.agent_handle_buf[:], "")
	app.agent_name_text = admin_copy_into(app.agent_name_buf[:], "")
	return true
}

submit_rename_workspace :: proc(app: ^Desktop_App) -> bool {
	new_name := strings.trim_space(app.ws_rename_text)
	if new_name == "" {
		set_status_banner(app, "Workspace name cannot be empty")
		return true
	}
	sync.mutex_lock(&app.client_state.mu)
	ws_id := strings.clone(app.client_state.active_workspace_id, context.temp_allocator)
	cur_ws: protocol.Workspace
	for w in app.client_state.workspaces {
		if w.id == app.client_state.active_workspace_id {
			cur_ws = w
			break
		}
	}
	can_admin := is_workspace_admin_for(app.client_state.me, app.client_state.has_me, cur_ws)
	same_name := cur_ws.name == new_name
	sync.mutex_unlock(&app.client_state.mu)

	if !can_admin {
		set_status_banner(app, "Only workspace owners and admins can rename this workspace")
		return true
	}
	if same_name || ws_id == "" {
		return true
	}
	sync.mutex_lock(&app.job_mu)
	app.ws_renaming = true
	sync.mutex_unlock(&app.job_mu)
	enqueue_job(app, {kind = .Rename_Workspace, str1 = ws_id, str2 = new_name})
	return true
}

submit_create_channel :: proc(app: ^Desktop_App) -> bool {
	name := sanitize_channel_name_input(app.new_ch_name_text, context.temp_allocator)
	if name == "" {
		set_status_banner(app, "Enter a channel name (letters, numbers, hyphens)")
		return true
	}
	kind := app.new_ch_private ? "private" : "public"
	topic := strings.trim_space(app.new_ch_topic_text)
	enqueue_job(app, {kind = .Create_Channel, str1 = name, str2 = kind, str3 = topic})
	app.new_ch_name_text = admin_copy_into(app.new_ch_name_buf[:], "")
	app.new_ch_topic_text = admin_copy_into(app.new_ch_topic_buf[:], "")
	app.new_ch_private = false
	app.right_panel = .None
	return true
}

submit_start_dm :: proc(app: ^Desktop_App) -> bool {
	if app.new_dm_selected_count == 0 {
		set_status_banner(app, "Select at least one person or AI agent")
		return true
	}
	parts := make([dynamic]string, 0, app.new_dm_selected_count, context.temp_allocator)
	for i in 0 ..< app.new_dm_selected_count {
		id_s := string(app.new_dm_selected_ids[i][:app.new_dm_selected_lens[i]])
		if id_s != "" {
			append(&parts, id_s)
		}
	}
	if len(parts) == 0 {
		return false
	}
	joined := strings.join(parts[:], ",", context.temp_allocator)
	enqueue_job(app, {kind = .Create_DM, str1 = joined})
	app.new_dm_selected_count = 0
	app.new_dm_filter_text = admin_copy_into(app.new_dm_filter_buf[:], "")
	app.right_panel = .None
	return true
}

// Filters and sorts eligible active DM participants (online first, humans before
// agents, then alphabetical by display name — matching Web NewDmModal parity).
collect_dm_candidates :: proc(
	actors: []protocol.Actor,
	me_id: string,
	online_ids: map[string]bool,
	query: string,
	allocator := context.temp_allocator,
) -> []protocol.Actor {
	q := strings.to_lower(strings.trim_left(strings.trim_space(query), "@"), context.temp_allocator)
	out := make([dynamic]protocol.Actor, 0, len(actors), allocator)
	for a in actors {
		if a.status != "active" || (me_id != "" && a.id == me_id) {
			continue
		}
		if q != "" {
			dn := strings.to_lower(a.display_name, context.temp_allocator)
			hd := strings.to_lower(a.handle, context.temp_allocator)
			if !strings.contains(dn, q) && !strings.contains(hd, q) {
				continue
			}
		}
		append(&out, a)
	}

	Sort_Ctx :: struct {
		online: map[string]bool,
	}
	// Simple deterministic insertion sort (small workspace actor lists, no closures needed).
	for i := 1; i < len(out); i += 1 {
		key := out[i]
		j := i - 1
		for j >= 0 {
			a := out[j]
			b := key
			oa := 1 if online_ids[a.id] else 0
			ob := 1 if online_ids[b.id] else 0
			swap := false
			if oa != ob {
				swap = ob > oa
			} else if a.kind != b.kind {
				swap = b.kind == "human" && a.kind != "human"
			} else {
				an := a.display_name if a.display_name != "" else a.handle
				bn := b.display_name if b.display_name != "" else b.handle
				swap = strings.to_lower(bn, context.temp_allocator) < strings.to_lower(an, context.temp_allocator)
			}
			if !swap {
				break
			}
			out[j + 1] = out[j]
			j -= 1
		}
		out[j + 1] = key
	}
	return out[:]
}

// Sorts workspace AI agents (active first, then newest first).
collect_workspace_agents :: proc(actors: []protocol.Actor, allocator := context.temp_allocator) -> []protocol.Actor {
	out := make([dynamic]protocol.Actor, 0, len(actors), allocator)
	for a in actors {
		if a.kind == "agent" {
			append(&out, a)
		}
	}
	slice.sort_by(out[:], proc(a, b: protocol.Actor) -> bool {
		if a.status != b.status {
			return a.status == "active"
		}
		return a.created_at > b.created_at
	})
	return out[:]
}

build_admin_panel :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w, h: f32) {
	t := app.theme
	pad: f32 = 14
	iw := w - pad * 2
	cur_y := y + HEADER_H + 12

	// Snapshot relevant client_state + job state.
	sync.mutex_lock(&app.client_state.mu)
	me := app.client_state.me
	has_me := app.client_state.has_me
	cur_ws: protocol.Workspace
	for ws in app.client_state.workspaces {
		if ws.id == app.client_state.active_workspace_id {
			cur_ws = ws
			break
		}
	}
	agents := collect_workspace_agents(app.client_state.actors[:], context.temp_allocator)
	acc_url := strings.clone(app.client_state.accounts_console_url, context.temp_allocator)
	paused_copy := make(map[string]bool, len(app.client_state.paused_agent_ids) + 1, context.temp_allocator)
	for k, v in app.client_state.paused_agent_ids {
		if v {
			paused_copy[k] = true
		}
	}
	working_copy := make(map[string]bool, len(agents) + 1, context.temp_allocator)
	now_ag_ts := protocol.now_unix()
	for ag in agents {
		if _, is_work := client.agent_live_status_locked(&app.client_state, ag.id, "", now_ag_ts); is_work {
			working_copy[ag.id] = true
		}
	}
	sync.mutex_unlock(&app.client_state.mu)

	active_agents := 0
	for ag in agents {
		if ag.status == "active" {
			active_agents += 1
		}
	}
	is_human := !has_me || me.kind == "human"
	is_admin := is_workspace_admin_for(me, has_me, cur_ws)

	sync.mutex_lock(&app.job_mu)
	minted_tok := strings.clone(app.minted_agent_token, context.temp_allocator)
	minted_hdl := strings.clone(app.minted_agent_handle, context.temp_allocator)
	minted_copied := app.minted_token_copied
	spawning := app.agent_spawning
	renaming := app.ws_renaming
	sync.mutex_unlock(&app.job_mu)

	// #36 Admin Tabs & Custom Emoji: 5-tab segmented bar (Agents | Archived | Audit | Emoji | Settings)
	_ = active_agents
	cur_y = build_admin_tab_bar(app, c, x + pad, cur_y, iw)

	app.admin_agent_count = 0

	if app.admin_tab == .Archived {
		build_admin_archived_tab(app, c, x + pad, cur_y, iw, y + h - 12, is_admin)
		return
	}
	if app.admin_tab == .Audit {
		build_admin_audit_tab(app, c, x + pad, cur_y, iw, y + h - 12, is_admin)
		return
	}
	if app.admin_tab == .Emoji {
		build_admin_emoji_tab(app, c, x + pad, cur_y, iw, y + h - 12, me, has_me, is_admin)
		return
	}

	if app.admin_tab == .Agents {
		cpad: f32 = 12
		ciw := iw - cpad * 2

		// 1. Highlighted one-time MCP Token Card (when an agent was just spawned).
		if minted_tok != "" {
			card_h: f32 = 132
			add_rect(app, c, ID_AGENT_TOK_CARD, "admin.token_card", {x + pad, cur_y, iw, card_h}, t.accent_soft, t.accent, 1, 9)
			tok_title := fmt.bprintf(app.minted_token_title_buf[:], "MCP Token · @%s", minted_hdl)
			add_label(app, c, ID_AGENT_TOK_TITLE, "admin.token_title", tok_title, {x + pad + cpad, cur_y + 9, ciw, 18}, {
				box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
			})
			add_label(app, c, ID_AGENT_TOK_SUB, "admin.token_sub", "Save this bearer token — shown only once.", {x + pad + cpad, cur_y + 28, ciw, 16}, {
				box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})

			tok_prev := format_token_preview(app.minted_token_preview_buf[:], minted_tok)
			add_rect(app, c, ID_AGENT_TOK_BOX, "admin.token_box", {x + pad + cpad, cur_y + 49, ciw, 30}, t.bg_surface, t.border, 1, 6)
			add_label(app, c, ID_AGENT_TOK_VAL, "admin.token_value", tok_prev, {x + pad + cpad + 8, cur_y + 50, ciw - 16, 28}, {
				box = .None, color = t.code_fg, font_size = 12, align = .Left, valign = .Middle, inset = 0,
			})
			if c.sel_n < MAX_SELECTABLE {
				app.selectable_targets[c.sel_n] = ID_AGENT_TOK_VAL
				c.sel_n += 1
			}

			dismiss_w: f32 = 76
			copy_w := ciw - dismiss_w - 8
			add_button(app, c, ID_AGENT_TOK_COPY, "admin.token_copy", minted_copied ? "Copied ✓" : "Copy Token", {x + pad + cpad, cur_y + 88, copy_w, 32}, {
				fill          = t.accent,
				hover         = t.accent_hover,
				border        = t.accent,
				text          = {255, 255, 255, 255},
				corner_radius = 7,
				font_size     = 12,
			})
			add_button(app, c, ID_AGENT_TOK_DISMISS, "admin.token_dismiss", "Dismiss", {x + pad + cpad + copy_w + 8, cur_y + 88, dismiss_w, 32}, {
				fill          = t.bg_surface,
				hover         = t.bg_hover,
				border        = t.border,
				text          = t.text_secondary,
				corner_radius = 7,
				font_size     = 12,
			})
			cur_y += card_h + 12
		}

		// 2. Inline Spawn AI Agent form (humans only) + "Configure Role & Channels…" full form trigger.
		if is_human {
			form_h: f32 = 196
			add_rect(app, c, ID_AGENT_FORM_CARD, "admin.spawn_card", {x + pad, cur_y, iw, form_h}, t.bg_card, t.border, 1, 9)
			add_label(app, c, ID_AGENT_FORM_TITLE, "admin.spawn_title", "Spawn AI Agent", {x + pad + cpad, cur_y + 10, ciw - 134, 20}, {
				box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
			})
			add_button(app, c, ID_SPAWN_OPEN_FULL_BTN, "admin.spawn_full", "Role & Channels…", {x + pad + cpad + ciw - 128, cur_y + 8, 128, 24}, {
				fill          = t.bg_surface,
				hover         = t.bg_hover,
				border        = t.accent,
				text          = t.accent_hover,
				corner_radius = 6,
				font_size     = 11,
			})
			add_label(app, c, ID_AGENT_HANDLE_LBL, "admin.handle_label", "Handle", {x + pad + cpad, cur_y + 33, ciw, 16}, {
				box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
			add_el(app, c, {info = {id = ID_AGENT_HANDLE_FLD, role = "admin.handle_input"}, kind = .Label, text = app.agent_handle_text, bounds = {x + pad + cpad, cur_y + 51, ciw, 34}})
			add_label(app, c, ID_AGENT_NAME_LBL, "admin.name_label", "Display Name (optional)", {x + pad + cpad, cur_y + 91, ciw, 16}, {
				box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
			add_el(app, c, {info = {id = ID_AGENT_NAME_FLD, role = "admin.name_input"}, kind = .Label, text = app.agent_name_text, bounds = {x + pad + cpad, cur_y + 109, ciw, 34}})
			add_button(app, c, ID_AGENT_SPAWN_BTN, "admin.spawn_btn", spawning ? "Spawning…" : "Spawn Agent", {x + pad + cpad, cur_y + 151, ciw, 34}, {
				fill          = t.accent,
				hover         = t.accent_hover,
				border        = t.accent,
				text          = {255, 255, 255, 255},
				corner_radius = 7,
				font_size     = 13,
			})
			cur_y += form_h + 14
		} else {
			add_label(app, c, ID_AGENT_NOTE_LBL, "admin.agent_note", "Only human members can spawn or revoke agents.", {x + pad, cur_y, iw, 22}, {
				box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
			})
			cur_y += 30
		}

		// 3. Workspace Agents list.
		hdr_s := fmt.bprintf(app.admin_list_hdr_buf[:], "WORKSPACE AGENTS (%d)", len(agents))
		add_label(app, c, ID_AGENT_LIST_HDR, "admin.agents_hdr", hdr_s, {x + pad + 2, cur_y, iw - 4, 18}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		cur_y += 24

		if len(agents) == 0 {
			add_label(app, c, ID_AGENT_EMPTY_LBL, "admin.agents_empty", "No AI agents in this workspace yet.", {x + pad + 2, cur_y, iw - 4, 22}, {
				box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
			})
		} else {
			max_bottom := y + h - 12
			for ag in agents {
				if app.admin_agent_count >= MAX_ADMIN_AGENTS || cur_y + 56 > max_bottom {
					break
				}
				idx := app.admin_agent_count
				app.admin_agent_ids[idx] = ag.id
				app.admin_agent_handles[idx] = ag.handle
				app.admin_agent_count += 1

				is_active := ag.status == "active"
				is_paused := is_active && paused_copy[ag.id]
				is_working := is_active && !is_paused && working_copy[ag.id]
				can_manage := can_manage_agent(me, has_me, cur_ws, ag)

				row_h: f32 = 56
				add_rect(app, c, ID_ADMIN_AGENT_CARD_BASE + dagda.Object_Id(idx), "admin.agent_card", {x + pad, cur_y, iw, row_h}, t.bg_card, t.border, 1, 8)

				// Right-aligned buttons (DM + Settings + Revoke for active agents).
				right_rx := x + pad + iw - 10
				if can_manage {
					rev_w: f32 = 52
					right_rx -= rev_w
					add_button(app, c, ID_ADMIN_AGENT_REVOKE_BASE + dagda.Object_Id(idx), "admin.agent_revoke", "Revoke", {right_rx, cur_y + 15, rev_w, 26}, {
						fill          = t.bg_surface,
						hover         = t.bg_hover,
						border        = t.danger,
						text          = t.danger,
						corner_radius = 6,
						font_size     = 11,
					})
					right_rx -= 5
					set_w: f32 = 56
					right_rx -= set_w
					add_button(app, c, ID_ADMIN_AGENT_SETTINGS_BASE + dagda.Object_Id(idx), "admin.agent_settings", "Settings", {right_rx, cur_y + 15, set_w, 26}, {
						fill          = t.bg_surface,
						hover         = t.bg_hover,
						border        = t.border,
						text          = t.text_primary,
						corner_radius = 6,
						font_size     = 11,
					})
					right_rx -= 5
				}
				if is_active {
					dm_w: f32 = 34
					right_rx -= dm_w
					add_button(app, c, ID_ADMIN_AGENT_DM_BASE + dagda.Object_Id(idx), "admin.agent_dm", "DM", {right_rx, cur_y + 15, dm_w, 26}, {
						fill          = t.bg_surface,
						hover         = t.bg_hover,
						border        = t.border,
						text          = t.text_primary,
						corner_radius = 6,
						font_size     = 11,
					})
					right_rx -= 6
				}

				text_x := x + pad + 10
				text_w := max(right_rx - text_x, 72)
				max_chars := max(int(text_w / 7), 10)
				dname := ag.display_name if ag.display_name != "" else ag.handle
				name_s := fmt.bprintf(app.admin_agent_name_bufs[idx][:], "%s", truncate_preview(dname, max_chars))
				status_word := "Revoked" if !is_active else (is_paused ? "Paused" : (is_working ? "Working" : "Active"))
				status_col := t.text_muted if !is_active else (t.amber_star if is_paused else (t.accent_hover if is_working else t.online_green))
				meta_raw := fmt.tprintf("@%s · %s", ag.handle, status_word)
				meta_s := fmt.bprintf(app.admin_agent_meta_bufs[idx][:], "%s", truncate_preview(meta_raw, max_chars + 4))

				add_button(app, c, ID_ADMIN_AGENT_INSPECT_BASE + dagda.Object_Id(idx), "admin.agent_name", name_s, {text_x, cur_y + 6, text_w, 22}, {
					fill = {0, 0, 0, 0}, hover = t.bg_hover, border = {0, 0, 0, 0}, text = is_active ? t.text_primary : t.text_muted, corner_radius = 5, font_size = 13, align = .Left, inset = 2,
				})
				add_label(app, c, ID_ADMIN_AGENT_META_BASE + dagda.Object_Id(idx), "admin.agent_meta", meta_s, {text_x + 2, cur_y + 29, text_w - 2, 18}, {
					box = .None, color = status_col, font_size = 11, align = .Left, valign = .Middle, inset = 0,
				})

				cur_y += row_h + 8
			}
		}
		return
	}

	// Tab 2: Settings
	sync_ws_rename_field(app)
	cpad: f32 = 12
	ciw := iw - cpad * 2

	// Card 1: Workspace Name
	ws_card_h: f32 = 144
	add_rect(app, c, ID_SETTINGS_WS_CARD, "settings.ws_card", {x + pad, cur_y, iw, ws_card_h}, t.bg_card, t.border, 1, 9)
	add_label(app, c, ID_SETTINGS_WS_TITLE, "settings.ws_title", "Workspace Name", {x + pad + cpad, cur_y + 10, ciw, 20}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
	})
	add_el(app, c, {info = {id = ID_WS_NAME_FLD, role = "settings.ws_name_input"}, kind = .Label, text = app.ws_rename_text, bounds = {x + pad + cpad, cur_y + 36, ciw, 36}})
	save_lbl := "Saving…" if renaming else "Save Name"
	add_button(app, c, ID_WS_NAME_SAVE_BTN, "settings.ws_name_save", save_lbl, {x + pad + cpad, cur_y + 80, ciw, 34}, {
		fill          = is_admin ? t.accent : t.bg_surface,
		hover         = is_admin ? t.accent_hover : t.bg_surface,
		border        = is_admin ? t.accent : t.border,
		text          = is_admin ? dagda.Color{255, 255, 255, 255} : t.text_muted,
		corner_radius = 7,
		font_size     = 13,
	})
	hint_s := "Owners & admins can update the display name." if is_admin else "Only owners & admins can rename this workspace."
	add_label(app, c, ID_SETTINGS_WS_HINT, "settings.ws_hint", hint_s, {x + pad + cpad, cur_y + 119, ciw, 16}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cur_y += ws_card_h + 12

	// Card 2: Workspace Info summary
	meta_h: f32 = 84
	add_rect(app, c, ID_SETTINGS_META_CARD, "settings.meta_card", {x + pad, cur_y, iw, meta_h}, t.bg_card, t.border, 1, 9)
	slug_s := fmt.bprintf(app.settings_slug_buf[:], "Slug:  %s", cur_ws.slug != "" ? cur_ws.slug : "—")
	role_word := cur_ws.role if cur_ws.role != "" else (is_admin ? "owner (local)" : "member")
	role_s := fmt.bprintf(app.settings_role_buf[:], "Your Role:  %s", role_word)
	gov_word := "Managed Organisation" if (cur_ws.external_org_id != "" || acc_url != "") else "Standalone Workspace"
	gov_s := fmt.bprintf(app.settings_gov_buf[:], "Governance:  %s", gov_word)
	add_label(app, c, ID_SETTINGS_META_SLUG, "settings.meta_slug", slug_s, {x + pad + cpad, cur_y + 10, ciw, 20}, {
		box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_SETTINGS_META_ROLE, "settings.meta_role", role_s, {x + pad + cpad, cur_y + 32, ciw, 20}, {
		box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_SETTINGS_META_GOV, "settings.meta_gov", gov_s, {x + pad + cpad, cur_y + 54, ciw, 20}, {
		box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	cur_y += meta_h + 12

	// Card 3: People & Invites (accounts.visioffice.app)
	desc_txt := "People, invites, and roles are managed centrally on accounts.visioffice.app."
	if acc_url == "" {
		desc_txt = "People, invites, and roles are managed centrally on accounts.visioffice.app for VisiOffice Cloud orgs (this server is in local mode)."
	}
	desc_m := sdlhost.measure_text(desc_txt, 12, max_width = ciw)
	desc_h := clamp(math.ceil(desc_m.height) + 12, 40, 86)
	people_h := 36 + desc_h + 10 + 36 + 14
	add_rect(app, c, ID_SETTINGS_PEOPLE_CARD, "settings.people_card", {x + pad, cur_y, iw, people_h}, t.bg_card, t.border, 1, 9)
	add_label(app, c, ID_SETTINGS_PEOPLE_TITLE, "settings.people_title", "People & Invites", {x + pad + cpad, cur_y + 10, ciw, 20}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
	})
	// Wrapped label applies 16pt horizontal + 12pt vertical field padding.
	add_label(app, c, ID_SETTINGS_PEOPLE_DESC, "settings.people_desc", desc_txt, {x + pad + cpad - 16, cur_y + 34 - 12, ciw + 32, desc_h + 24}, {
		box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Top, inset = 0,
	}, rich = true)
	if c.wrap_n < MAX_WRAP {
		app.wrap_targets[c.wrap_n] = ID_SETTINGS_PEOPLE_DESC
		c.wrap_n += 1
	}
	add_button(app, c, ID_SETTINGS_INVITE_BTN, "settings.invite_btn", "Open People & Invites ↗", {x + pad + cpad, cur_y + 36 + desc_h + 8, ciw, 36}, {
		fill          = t.accent,
		hover         = t.accent_hover,
		border        = t.accent,
		text          = {255, 255, 255, 255},
		corner_radius = 7,
		font_size     = 13,
	})
}

build_new_channel_panel :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w, h: f32) {
	_ = h
	t := app.theme
	pad: f32 = 14
	iw := w - pad * 2
	cpad: f32 = 12
	ciw := iw - cpad * 2
	cur_y := y + HEADER_H + 12

	card_h: f32 = 286
	add_rect(app, c, ID_NEW_CH_CARD, "new_ch.card", {x + pad, cur_y, iw, card_h}, t.bg_card, t.border, 1, 9)

	fy := cur_y + 12
	add_label(app, c, ID_NEW_CH_NAME_LBL, "new_ch.name_label", "Channel Name", {x + pad + cpad, fy, ciw, 18}, {
		box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	fy += 21
	add_el(app, c, {info = {id = ID_NEW_CH_NAME_FLD, role = "new_ch.name_input"}, kind = .Label, text = app.new_ch_name_text, bounds = {x + pad + cpad, fy, ciw, 36}})
	fy += 46

	add_label(app, c, ID_NEW_CH_VIS_LBL, "new_ch.vis_label", "Visibility", {x + pad + cpad, fy, ciw, 18}, {
		box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	fy += 21
	half_w := math.floor((ciw - 8) / 2)
	pub_sel := !app.new_ch_private
	priv_sel := app.new_ch_private
	add_button(app, c, ID_NEW_CH_PUB_BTN, "new_ch.public_btn", "# Public", {x + pad + cpad, fy, half_w, 34}, {
		fill          = pub_sel ? t.accent_soft : t.bg_surface,
		hover         = t.bg_hover,
		border        = pub_sel ? t.accent : t.border,
		text          = pub_sel ? t.text_primary : t.text_secondary,
		corner_radius = 7,
		font_size     = 12,
	})
	add_button(app, c, ID_NEW_CH_PRIV_BTN, "new_ch.private_btn", "Private", {x + pad + cpad + half_w + 8, fy, ciw - half_w - 8, 34}, {
		fill          = priv_sel ? t.accent_soft : t.bg_surface,
		hover         = t.bg_hover,
		border        = priv_sel ? t.accent : t.border,
		text          = priv_sel ? t.text_primary : t.text_secondary,
		corner_radius = 7,
		font_size     = 12,
	})
	fy += 38
	vis_hint := "Invited humans & agents only." if app.new_ch_private else "Visible to everyone & workspace agents."
	add_label(app, c, ID_NEW_CH_VIS_HINT, "new_ch.vis_hint", vis_hint, {x + pad + cpad, fy, ciw, 16}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	fy += 24

	add_label(app, c, ID_NEW_CH_TOPIC_LBL, "new_ch.topic_label", "Topic (optional)", {x + pad + cpad, fy, ciw, 18}, {
		box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	fy += 21
	add_el(app, c, {info = {id = ID_NEW_CH_TOPIC_FLD, role = "new_ch.topic_input"}, kind = .Label, text = app.new_ch_topic_text, bounds = {x + pad + cpad, fy, ciw, 36}})
	fy += 48

	cancel_w: f32 = 80
	create_w := ciw - cancel_w - 8
	add_button(app, c, ID_NEW_CH_CANCEL_BTN, "new_ch.cancel", "Cancel", {x + pad + cpad, fy, cancel_w, 36}, {
		fill          = t.bg_surface,
		hover         = t.bg_hover,
		border        = t.border,
		text          = t.text_secondary,
		corner_radius = 7,
		font_size     = 13,
	})
	add_button(app, c, ID_NEW_CH_SUBMIT_BTN, "new_ch.submit", "Create Channel", {x + pad + cpad + cancel_w + 8, fy, create_w, 36}, {
		fill          = t.accent,
		hover         = t.accent_hover,
		border        = t.accent,
		text          = {255, 255, 255, 255},
		corner_radius = 7,
		font_size     = 13,
	})
}

build_new_dm_panel :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w, h: f32) {
	t := app.theme
	pad: f32 = 14
	iw := w - pad * 2
	cur_y := y + HEADER_H + 10

	add_label(app, c, ID_NEW_DM_SUB_LBL, "new_dm.subtitle", "Select 1 person/agent for a DM, or 2+ for Group DM.", {x + pad, cur_y, iw, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cur_y += 24

	add_el(app, c, {info = {id = ID_NEW_DM_FILTER_FLD, role = "new_dm.filter"}, kind = .Label, text = app.new_dm_filter_text, bounds = {x + pad, cur_y, iw, 36}})
	cur_y += 46

	footer_h: f32 = 82
	footer_y := y + h - footer_h
	list_bottom := footer_y - 10

	sync.mutex_lock(&app.client_state.mu)
	me_id := app.client_state.me.id if app.client_state.has_me else ""
	candidates := collect_dm_candidates(
		app.client_state.actors[:],
		me_id,
		app.client_state.online_actor_ids,
		app.new_dm_filter_text,
		context.temp_allocator,
	)
	online_copy := make(map[string]bool, len(app.client_state.online_actor_ids), context.temp_allocator)
	for k, v in app.client_state.online_actor_ids {
		if v {
			online_copy[k] = true
		}
	}
	sync.mutex_unlock(&app.client_state.mu)

	app.new_dm_row_count = 0
	if len(candidates) == 0 {
		empty_txt := "No matching people or AI agents." if strings.trim_space(app.new_dm_filter_text) != "" else "No other workspace members or AI agents yet."
		add_label(app, c, ID_NEW_DM_EMPTY_LBL, "new_dm.empty", empty_txt, {x + pad + 2, cur_y + 4, iw - 4, 22}, {
			box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
	} else {
		row_h: f32 = 40
		max_chars := max(int((iw - 24) / 7), 22)
		for cand in candidates {
			if app.new_dm_row_count >= MAX_DM_PICKER_ROWS || cur_y + row_h > list_bottom {
				break
			}
			idx := app.new_dm_row_count
			app.new_dm_row_actor_ids[idx] = cand.id
			app.new_dm_row_count += 1

			selected := new_dm_is_selected(app, cand.id)
			online := online_copy[cand.id]
			dname := cand.display_name if cand.display_name != "" else cand.handle
			prefix := "✓  " if selected else ("●  " if online else "○  ")
			suffix := "  [AI]" if cand.kind == "agent" else ""
			raw_lbl := fmt.tprintf("%s%s  @%s%s", prefix, dname, cand.handle, suffix)
			lbl := fmt.bprintf(app.new_dm_row_labels[idx][:], "%s", truncate_preview(raw_lbl, max_chars))

			add_button(app, c, ID_NEW_DM_ROW_BASE + dagda.Object_Id(idx), "new_dm.actor_row", lbl, {x + pad, cur_y, iw, row_h}, {
				fill          = selected ? t.accent_soft : t.bg_card,
				hover         = t.bg_hover,
				border        = selected ? t.accent : t.border,
				text          = selected ? t.text_primary : t.text_secondary,
				corner_radius = 8,
				font_size     = 13,
				align         = .Left,
				inset         = 12,
			})
			cur_y += row_h + 6
		}
	}

	// Pinned bottom footer with selection count, optional Clear button, and Start button.
	add_rect(app, c, ID_NEW_DM_FOOTER_DIV, "new_dm.footer_div", {x + 1, footer_y, w - 1, 1}, t.border)
	sel_n := app.new_dm_selected_count
	sel_lbl: string
	if sel_n == 0 {
		sel_lbl = "Select 1+ participants"
	} else if sel_n == 1 {
		sel_lbl = "1 participant selected · 1:1 DM"
	} else {
		sel_lbl = fmt.bprintf(app.new_dm_sel_buf[:], "%d selected · Group DM (%d total)", sel_n, sel_n + 1)
	}
	clear_w: f32 = sel_n > 0 ? 54 : 0
	add_label(app, c, ID_NEW_DM_SEL_LBL, "new_dm.selected_summary", sel_lbl, {x + pad, footer_y + 10, iw - clear_w - (sel_n > 0 ? 6 : 0), 20}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	if sel_n > 0 {
		add_button(app, c, ID_NEW_DM_CLEAR_BTN, "new_dm.clear", "Clear", {x + pad + iw - clear_w, footer_y + 8, clear_w, 24}, {
			fill          = t.bg_surface,
			hover         = t.bg_hover,
			border        = t.border,
			text          = t.text_secondary,
			corner_radius = 6,
			font_size     = 11,
		})
	}

	start_lbl: string
	if sel_n > 1 {
		start_lbl = fmt.bprintf(app.new_dm_start_buf[:], "Start Group DM (%d)", sel_n + 1)
	} else {
		start_lbl = "Start Direct Message"
	}
	add_button(app, c, ID_NEW_DM_START_BTN, "new_dm.start", start_lbl, {x + pad, footer_y + 36, iw, 36}, {
		fill          = sel_n > 0 ? t.accent : t.bg_surface,
		hover         = sel_n > 0 ? t.accent_hover : t.bg_surface,
		border        = sel_n > 0 ? t.accent : t.border,
		text          = sel_n > 0 ? dagda.Color{255, 255, 255, 255} : t.text_muted,
		corner_radius = 8,
		font_size     = 13,
	})
}
