package main

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

@(private = "file")
ap_copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	if n < len(src) {
		for n > 0 && (src[n] & 0xC0) == 0x80 {
			n -= 1
		}
	}
	if n > 0 {
		copy(dst[:n], src[:n])
	}
	return string(dst[:n])
}

@(private = "file")
ap_canonical_autonomy :: proc(s: string) -> string {
	switch s {
	case "suggest":
		return "suggest"
	case "act":
		return "act"
	}
	return "on_request"
}

@(private = "file")
ap_canonical_send_mode :: proc(s: string) -> string {
	if s == "direct" {
		return "direct"
	}
	return "draft"
}

@(private = "file")
ap_canonical_runtime :: proc(s: string) -> string {
	if s == "external" {
		return "external"
	}
	return "hosted"
}

// Returns true when `me` is allowed to manage `agent` (human workspace owner/admin OR the agent's owner).
can_manage_agent :: proc(me: protocol.Actor, has_me: bool, ws: protocol.Workspace, agent: protocol.Actor) -> bool {
	if !has_me || me.kind != "human" || agent.kind != "agent" || agent.status != "active" {
		return false
	}
	if is_workspace_admin_for(me, has_me, ws) {
		return true
	}
	return agent.owner_actor_id != "" && agent.owner_actor_id == me.id
}

// Opens the full Agent Profile right panel and fetches a fresh profile from the server.
open_agent_profile_panel :: proc(app: ^Desktop_App, actor_id: string) {
	if actor_id == "" {
		return
	}
	app.ws_picker_open = false
	app.emoji_picker_open = false
	app.emoji_picker_msg_id = ""
	close_msg_popovers(app)
	app.agents.profile_actor_id = ap_copy_into(app.agents.profile_actor_buf[:], actor_id)
	app.right_panel = .Agent_Profile
	enqueue_job(app, {kind = .Load_Agent_Profile, str1 = actor_id})
}

// Opens the full Spawn Agent right panel, initializing default autonomy/send_mode and pre-selecting
// the active channel (or #general).
open_spawn_agent_panel :: proc(app: ^Desktop_App) {
	app.ws_picker_open = false
	app.emoji_picker_open = false
	app.emoji_picker_msg_id = ""
	close_msg_popovers(app)
	app.agents.spawn_autonomy = "on_request"
	app.agents.spawn_send_mode = "draft"
	app.agents.spawn_instr_text = ap_copy_into(app.agents.spawn_instr_buf[:], "")
	app.agents.spawn_joined_ui_buf = {}
	sync.mutex_lock(&app.job_mu)
	app.agents.spawn_joined_summary = {}
	sync.mutex_unlock(&app.job_mu)

	// Populate selectable public/private channels and default-select active channel (or #general).
	app.agents.spawn_ch_count = 0
	sync.mutex_lock(&app.client_state.mu)
	active_cid := app.client_state.active_channel_id
	general_slot := -1
	active_slot := -1
	for ch in app.client_state.channels {
		if ch.archived_at > 0 || (ch.kind != "public" && ch.kind != "private") {
			continue
		}
		if app.agents.spawn_ch_count >= MAX_SPAWN_CHANNELS {
			break
		}
		slot := app.agents.spawn_ch_count
		n := min(len(ch.id), len(app.agents.spawn_ch_ids[slot]))
		copy(app.agents.spawn_ch_ids[slot][:n], ch.id[:n])
		app.agents.spawn_ch_lens[slot] = n
		app.agents.spawn_ch_selected[slot] = false
		if ch.id == active_cid {
			active_slot = slot
		}
		if ch.name == "general" {
			general_slot = slot
		}
		app.agents.spawn_ch_count += 1
	}
	sync.mutex_unlock(&app.client_state.mu)

	if active_slot >= 0 {
		app.agents.spawn_ch_selected[active_slot] = true
	} else if general_slot >= 0 {
		app.agents.spawn_ch_selected[general_slot] = true
	}
	app.right_panel = .Spawn_Agent
}

// Opens the Agent Settings right panel for owners/admins.
open_agent_settings_panel :: proc(app: ^Desktop_App, actor_id: string, tab: Agent_Settings_Tab = .Profile) {
	if actor_id == "" {
		return
	}
	app.ws_picker_open = false
	app.emoji_picker_open = false
	app.emoji_picker_msg_id = ""
	close_msg_popovers(app)
	app.agents.settings_actor_id = ap_copy_into(app.agents.settings_actor_buf[:], actor_id)
	app.agents.settings_tab = tab
	app.agents.settings_confirm_rev = false
	app.agents.auto_form_open = false
	app.agents.auto_edit_id = ""
	sync_agent_settings_form_from_state(app, force = true)
	app.right_panel = .Agent_Settings
	enqueue_job(app, {kind = .Load_Agent_Profile, str1 = actor_id})
	enqueue_job(app, {kind = .Load_Agent_Automations, str1 = actor_id})
}

sync_agent_settings_form_from_state :: proc(app: ^Desktop_App, force := false) {
	aid := app.agents.settings_actor_id
	if aid == "" {
		return
	}
	prof: protocol.Agent_Profile
	has_prof := false
	sync.mutex_lock(&app.client_state.mu)
	if p, ok := app.client_state.agent_profiles_by_id[aid]; ok {
		prof = client.clone_agent_profile(p, context.temp_allocator)
		has_prof = true
	}
	sync.mutex_unlock(&app.client_state.mu)

	if !force && app.agents.settings_synced_id == aid && (!has_prof || app.agents.settings_synced_upd == prof.updated_at) {
		return
	}
	app.agents.settings_synced_id = ap_copy_into(app.agents.settings_synced_buf[:], aid)
	app.agents.settings_synced_upd = prof.updated_at if has_prof else 0
	app.agents.set_instr_dirty = false
	app.agents.set_instr_truncated = false
	app.agents.set_extra_tool_count = 0

	if has_prof {
		app.agents.set_instr_truncated = len(prof.instructions) > len(app.agents.set_instr_buf)
		app.agents.set_instr_text = ap_copy_into(app.agents.set_instr_buf[:], prof.instructions)
		app.agents.set_model_text = ap_copy_into(app.agents.set_model_buf[:], prof.model)
		app.agents.set_autonomy = ap_canonical_autonomy(prof.autonomy)
		app.agents.set_send_mode = ap_canonical_send_mode(prof.send_mode)
		app.agents.set_runtime = ap_canonical_runtime(prof.runtime)
		if b, has_b := prof.daily_turn_budget.?; has_b {
			app.agents.set_budget_text = fmt.bprintf(app.agents.set_budget_buf[:], "%d", b)
		} else {
			app.agents.set_budget_text = ap_copy_into(app.agents.set_budget_buf[:], "")
		}
		if custom, has_custom := prof.allowed_tools.?; has_custom {
			app.agents.set_use_def_tools = false
			for opt, i in client.AGENT_TOOL_OPTIONS {
				found := false
				for ct in custom {
					if ct == opt.id {
						found = true
						break
					}
				}
				app.agents.set_tool_flags[i] = found
			}
			// Preserve any future/unknown server tools not in AGENT_TOOL_OPTIONS so saving never strips them.
			for ct in custom {
				if ct == "" {
					continue
				}
				known := false
				for opt in client.AGENT_TOOL_OPTIONS {
					if ct == opt.id {
						known = true
						break
					}
				}
				if !known && app.agents.set_extra_tool_count < MAX_UNKNOWN_AGENT_TOOLS {
					slot := app.agents.set_extra_tool_count
					copied := ap_copy_into(app.agents.set_extra_tools[slot][:], ct)
					app.agents.set_extra_tool_lens[slot] = len(copied)
					app.agents.set_extra_tool_count += 1
				}
			}
		} else {
			app.agents.set_use_def_tools = true
			for opt, i in client.AGENT_TOOL_OPTIONS {
				app.agents.set_tool_flags[i] = opt.default_safe
			}
		}
	} else {
		app.agents.set_instr_text = ap_copy_into(app.agents.set_instr_buf[:], "")
		app.agents.set_model_text = ap_copy_into(app.agents.set_model_buf[:], "")
		app.agents.set_budget_text = ap_copy_into(app.agents.set_budget_buf[:], "")
		app.agents.set_autonomy = "on_request"
		app.agents.set_send_mode = "draft"
		app.agents.set_runtime = "hosted"
		app.agents.set_use_def_tools = true
		for opt, i in client.AGENT_TOOL_OPTIONS {
			app.agents.set_tool_flags[i] = opt.default_safe
		}
	}
}

// --- 1. Build Extended Spawn Agent Right Panel ---
build_spawn_agent_panel :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w, h: f32) {
	t := app.theme
	pad: f32 = 14
	iw := w - pad * 2
	cpad: f32 = 12
	ciw := iw - cpad * 2
	cur_y := y + HEADER_H + 10

	add_button(app, c, ID_SPAWN_BACK_BTN, "spawn.back", "← Back to Agents", {x + pad, cur_y, 128, 26}, {
		fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_secondary, corner_radius = 6, font_size = 11,
	})
	cur_y += 34

	sync.mutex_lock(&app.job_mu)
	minted_tok := strings.clone(app.minted_agent_token, context.temp_allocator)
	minted_hdl := strings.clone(app.minted_agent_handle, context.temp_allocator)
	minted_copied := app.minted_token_copied
	spawning := app.agent_spawning
	raw_joined := strings.trim_right(string(app.agents.spawn_joined_summary[:]), "\x00")
	joined_s := ap_copy_into(app.agents.spawn_joined_ui_buf[:], raw_joined)
	sync.mutex_unlock(&app.job_mu)

	// One-time minted bearer token display card (preserved after spawning!).
	if minted_tok != "" {
		card_h: f32 = joined_s != "" ? 148 : 128
		add_rect(app, c, ID_AGENT_TOK_CARD, "spawn.token_card", {x + pad, cur_y, iw, card_h}, t.accent_soft, t.accent, 1, 9)
		tok_title := fmt.bprintf(app.minted_token_title_buf[:], "Agent Token · @%s", minted_hdl)
		add_label(app, c, ID_AGENT_TOK_TITLE, "spawn.token_title", tok_title, {x + pad + cpad, cur_y + 8, ciw, 18}, {
			box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		add_label(app, c, ID_AGENT_TOK_SUB, "spawn.token_sub", "Save this bearer token — shown only once.", {x + pad + cpad, cur_y + 26, ciw, 16}, {
			box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		tok_prev := format_token_preview(app.minted_token_preview_buf[:], minted_tok)
		add_rect(app, c, ID_AGENT_TOK_BOX, "spawn.token_box", {x + pad + cpad, cur_y + 45, ciw, 28}, t.bg_surface, t.border, 1, 6)
		add_label(app, c, ID_AGENT_TOK_VAL, "spawn.token_value", tok_prev, {x + pad + cpad + 8, cur_y + 46, ciw - 16, 26}, {
			box = .None, color = t.code_fg, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		if c.sel_n < MAX_SELECTABLE {
			app.selectable_targets[c.sel_n] = ID_AGENT_TOK_VAL
			c.sel_n += 1
		}
		btn_y := cur_y + 80
		if joined_s != "" {
			add_label(app, c, ID_SPAWN_JOINED_LBL, "spawn.joined_channels", joined_s, {x + pad + cpad, cur_y + 78, ciw, 18}, {
				box = .None, color = t.online_green, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
			btn_y = cur_y + 100
		}
		dismiss_w: f32 = 76
		copy_w := ciw - dismiss_w - 8
		add_button(app, c, ID_AGENT_TOK_COPY, "spawn.token_copy", minted_copied ? "Copied ✓" : "Copy Token", {x + pad + cpad, btn_y, copy_w, 30}, {
			fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 7, font_size = 12,
		})
		add_button(app, c, ID_AGENT_TOK_DISMISS, "spawn.token_dismiss", "Dismiss", {x + pad + cpad + copy_w + 8, btn_y, dismiss_w, 30}, {
			fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_secondary, corner_radius = 7, font_size = 12,
		})
		cur_y += card_h + 10
	}

	// Main Spawn Agent Form Card (always clamped inside panel bounds so Submit stays visible on shorter windows).
	avail_h := max(y + h - cur_y - 10, 200)
	if y + h - cur_y - 10 > 0 {
		avail_h = y + h - cur_y - 10
	}
	compact := avail_h < 390
	lbl_h: f32 = 14 if compact else 16
	lbl_step: f32 = 15 if compact else 18
	fld_h: f32 = 26 if compact else 32
	btn_h: f32 = 24 if compact else 28
	row_gap: f32 = 4 if compact else 8
	submit_h: f32 = 30 if compact else 36
	instr_h: f32 = clamp(avail_h - 236, 30, 56) if compact else 60

	add_rect(app, c, ID_AGENT_FORM_CARD, "spawn.card", {x + pad, cur_y, iw, avail_h}, t.bg_card, t.border, 1, 9)
	fy := cur_y + (8 if compact else 10)
	btn_bottom_y := cur_y + avail_h - submit_h - 8

	// Handle + Display Name side-by-side
	half_w := math.floor((ciw - 8) / 2)
	add_label(app, c, ID_AGENT_HANDLE_LBL, "spawn.handle_lbl", "Handle", {x + pad + cpad, fy, half_w, lbl_h}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_AGENT_NAME_LBL, "spawn.name_lbl", "Display Name", {x + pad + cpad + half_w + 8, fy, ciw - half_w - 8, lbl_h}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	fy += lbl_step
	add_el(app, c, {info = {id = ID_AGENT_HANDLE_FLD, role = "spawn.handle_input"}, kind = .Label, text = app.agent_handle_text, bounds = {x + pad + cpad, fy, half_w, fld_h}})
	add_el(app, c, {info = {id = ID_AGENT_NAME_FLD, role = "spawn.name_input"}, kind = .Label, text = app.agent_name_text, bounds = {x + pad + cpad + half_w + 8, fy, ciw - half_w - 8, fld_h}})
	fy += fld_h + row_gap

	// Role / Instructions
	add_label(app, c, ID_SPAWN_INSTR_LBL, "spawn.instr_lbl", "Role & Instructions", {x + pad + cpad, fy, ciw, lbl_h}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	fy += lbl_step
	add_el(app, c, {info = {id = ID_SPAWN_INSTR_FLD, role = "spawn.instr_input"}, kind = .Label, text = app.agents.spawn_instr_text, bounds = {x + pad + cpad, fy, ciw, instr_h}})
	if c.wrap_n < MAX_WRAP {
		app.wrap_targets[c.wrap_n] = ID_SPAWN_INSTR_FLD
		c.wrap_n += 1
	}
	fy += instr_h + row_gap

	// Autonomy selector: Only when asked / Suggest / Act
	add_label(app, c, ID_SPAWN_AUTO_LBL, "spawn.autonomy_lbl", "Autonomy", {x + pad + cpad, fy, ciw, lbl_h}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	fy += lbl_step
	ag_gap: f32 = 4
	w_ask := math.floor(ciw * 0.44)
	w_sug := math.floor((ciw - w_ask - ag_gap * 2) * 0.55)
	w_act := ciw - w_ask - w_sug - ag_gap * 2
	ask_sel := app.agents.spawn_autonomy == "on_request" || app.agents.spawn_autonomy == ""
	sug_sel := app.agents.spawn_autonomy == "suggest"
	act_sel := app.agents.spawn_autonomy == "act"
	add_button(app, c, ID_SPAWN_AUTO_ASK_BTN, "spawn.auto_ask", "Only when asked", {x + pad + cpad, fy, w_ask, btn_h}, {
		fill = ask_sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = ask_sel ? t.accent : t.border, text = ask_sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 11,
	})
	add_button(app, c, ID_SPAWN_AUTO_SUG_BTN, "spawn.auto_suggest", "Suggest", {x + pad + cpad + w_ask + ag_gap, fy, w_sug, btn_h}, {
		fill = sug_sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = sug_sel ? t.accent : t.border, text = sug_sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 11,
	})
	add_button(app, c, ID_SPAWN_AUTO_ACT_BTN, "spawn.auto_act", "Act", {x + pad + cpad + w_ask + w_sug + ag_gap * 2, fy, w_act, btn_h}, {
		fill = act_sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = act_sel ? t.accent : t.border, text = act_sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 11,
	})
	fy += btn_h + row_gap

	// Send Mode selector: Draft for approval / Post directly
	add_label(app, c, ID_SPAWN_SEND_LBL, "spawn.send_lbl", "Send Mode", {x + pad + cpad, fy, ciw, lbl_h}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	fy += lbl_step
	draft_sel := app.agents.spawn_send_mode != "direct"
	direct_sel := app.agents.spawn_send_mode == "direct"
	add_button(app, c, ID_SPAWN_SEND_DRAFT_BTN, "spawn.send_draft", "Draft for approval", {x + pad + cpad, fy, half_w, btn_h}, {
		fill = draft_sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = draft_sel ? t.accent : t.border, text = draft_sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 11,
	})
	add_button(app, c, ID_SPAWN_SEND_DIRECT_BTN, "spawn.send_direct", "Post directly", {x + pad + cpad + half_w + 8, fy, ciw - half_w - 8, btn_h}, {
		fill = direct_sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = direct_sel ? t.accent : t.border, text = direct_sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 11,
	})
	fy += btn_h + row_gap

	// Channels to join (2-column toggle chips; only rendered when vertical space fits cleanly above Submit).
	if fy + lbl_step + 26 <= btn_bottom_y - 4 {
		add_label(app, c, ID_SPAWN_CH_LBL, "spawn.channels_lbl", "Channels to Join", {x + pad + cpad, fy, ciw, lbl_h}, {
			box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		fy += lbl_step

		sync.mutex_lock(&app.client_state.mu)
		ch_names := make(map[string]string, len(app.client_state.channels) + 1, context.temp_allocator)
		for ch in app.client_state.channels {
			ch_names[strings.clone(ch.id, context.temp_allocator)] = strings.clone(ch.name, context.temp_allocator)
		}
		sync.mutex_unlock(&app.client_state.mu)

		col_w := math.floor((ciw - 6) / 2)
		for i in 0 ..< app.agents.spawn_ch_count {
			row := i / 2
			col := i % 2
			cy := fy + f32(row) * 30
			if cy + 26 > btn_bottom_y - 6 {
				break
			}
			cid := string(app.agents.spawn_ch_ids[i][:app.agents.spawn_ch_lens[i]])
			cname := ch_names[cid]
			if cname == "" {
				cname = cid
			}
			sel := app.agents.spawn_ch_selected[i]
			lbl := fmt.bprintf(app.agents.spawn_ch_labels[i][:], "%s#%s", sel ? "✓ " : "", truncate_preview(cname, 15))
			cx := x + pad + cpad + f32(col) * (col_w + 6)
			add_button(app, c, ID_SPAWN_CH_BTN_BASE + dagda.Object_Id(i), "spawn.channel_toggle", lbl, {cx, cy, col_w, 26}, {
				fill = sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = sel ? t.accent : t.border, text = sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 11, align = .Left, inset = 8,
			})
		}
	}

	// Submit button pinned inside the bottom of the card.
	add_button(app, c, ID_AGENT_SPAWN_BTN, "spawn.submit", spawning ? "Spawning…" : "Spawn Agent", {x + pad + cpad, btn_bottom_y, ciw, submit_h}, {
		fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 7, font_size = 13,
	})
}

submit_spawn_agent_full :: proc(app: ^Desktop_App) -> bool {
	sync.mutex_lock(&app.client_state.mu)
	is_human := !app.client_state.has_me || app.client_state.me.kind == "human"
	sync.mutex_unlock(&app.client_state.mu)
	if !is_human {
		set_status_banner(app, "Only human workspace members can spawn AI agents")
		return false
	}

	raw_handle := strings.trim_left(strings.trim_space(app.agent_handle_text), "@")
	handle, _, ok := client.parse_agent_args(raw_handle, context.temp_allocator)
	if !ok || handle == "" {
		set_status_banner(app, "Enter a valid agent handle (e.g. scout)")
		return false
	}
	display := strings.trim_space(app.agent_name_text)
	if display == "" {
		display = handle
	}

	// Pack instructions|autonomy|send_mode in str3 and comma-joined channel IDs in att_ids[0]
	instr := strings.trim_space(app.agents.spawn_instr_text)
	autonomy := app.agents.spawn_autonomy if app.agents.spawn_autonomy != "" else "on_request"
	send_mode := app.agents.spawn_send_mode if app.agents.spawn_send_mode != "" else "draft"

	selected_cids := make([dynamic]string, 0, app.agents.spawn_ch_count, context.temp_allocator)
	for i in 0 ..< app.agents.spawn_ch_count {
		if app.agents.spawn_ch_selected[i] {
			cid := string(app.agents.spawn_ch_ids[i][:app.agents.spawn_ch_lens[i]])
			if cid != "" {
				append(&selected_cids, cid)
			}
		}
	}
	joined_cids := strings.join(selected_cids[:], ",", context.temp_allocator)

	sync.mutex_lock(&app.job_mu)
	app.agent_spawning = true
	sync.mutex_unlock(&app.job_mu)

	job := Net_Job{
		kind = .Create_Agent_Full,
		str1 = handle,
		str2 = display,
		str3 = instr,
	}
	job.att_ids[0] = autonomy
	job.att_ids[1] = send_mode
	job.att_ids[2] = joined_cids
	job.att_count = 3
	enqueue_job(app, job)

	app.agent_handle_text = ap_copy_into(app.agent_handle_buf[:], "")
	app.agent_name_text = ap_copy_into(app.agent_name_buf[:], "")
	app.agents.spawn_instr_text = ap_copy_into(app.agents.spawn_instr_buf[:], "")
	return true
}

// --- 2. Build Agent Profile Right Panel ---
build_agent_profile_panel :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w, h: f32) {
	t := app.theme
	pad: f32 = 14
	iw := w - pad * 2
	cpad: f32 = 12
	ciw := iw - cpad * 2
	cur_y := y + HEADER_H + 12

	aid := app.agents.profile_actor_id
	if aid == "" {
		return
	}

	// Snapshot agent, profile, owner, live status, and management permissions
	// (clone all borrowed strings into context.temp_allocator BEFORE unlocking client_state.mu).
	dname := aid
	hdl := aid
	found_agent := false
	is_revoked := false
	prof: protocol.Agent_Profile
	has_prof := false
	owner_name := "—"
	client_name := ""
	is_paused := false
	has_live := false
	can_manage := false
	live_line := ""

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
	agent: protocol.Actor
	for a in app.client_state.actors {
		if a.id == aid {
			agent = a
			found_agent = true
			break
		}
	}
	if found_agent {
		raw_d := agent.display_name if agent.display_name != "" else (agent.handle if agent.handle != "" else aid)
		dname = strings.clone(raw_d, context.temp_allocator)
		raw_h := agent.handle if agent.handle != "" else aid
		hdl = strings.clone(raw_h, context.temp_allocator)
		is_revoked = agent.status == "revoked"
		if agent.owner_actor_id != "" {
			owner_name = strings.clone(agent.owner_actor_id, context.temp_allocator)
			for a in app.client_state.actors {
				if a.id == agent.owner_actor_id {
					d := a.display_name if a.display_name != "" else a.handle
					owner_name = fmt.tprintf("%s (@%s)", d, a.handle)
					break
				}
			}
		}
	}
	if p, ok := app.client_state.agent_profiles_by_id[aid]; ok {
		prof = client.clone_agent_profile(p, context.temp_allocator)
		has_prof = true
	}
	if cn, ok := app.client_state.agent_clients_by_id[aid]; ok && cn != "" {
		client_name = strings.clone(cn, context.temp_allocator)
	} else if has_prof && prof.client_name != "" {
		client_name = strings.clone(prof.client_name, context.temp_allocator)
	}
	is_paused = !is_revoked && ((has_prof && !prof.enabled) || app.client_state.paused_agent_ids[aid])
	live_status, live_ok := client.agent_live_status_locked(&app.client_state, aid, "", protocol.now_unix())
	has_live = live_ok
	if has_live {
		tmp_arr := [1]protocol.Agent_Status{live_status}
		live_line = format_agent_statuses_line(app.agents.prof_banner_buf[:], tmp_arr[:], app.client_state.actors[:], prefs_name_display(app))
	}
	can_manage = found_agent && can_manage_agent(me, has_me, cur_ws, agent)
	sync.mutex_unlock(&app.client_state.mu)

	// Header Card
	hdr_h: f32 = 72
	add_rect(app, c, ID_AG_PROF_HEADER_CARD, "agent_profile.header", {x + pad, cur_y, iw, hdr_h}, t.bg_card, t.border, 1, 9)
	add_rect(app, c, ID_AG_PROF_AV_BG, "agent_profile.avatar_bg", {x + pad + cpad, cur_y + 14, 42, 42}, t.accent_soft, t.accent, 1, 10)
	add_svg_icon(app, c, ID_AG_PROF_AV_ICON, "agent_profile.avatar_icon", IMG_ICON_BOT, {x + pad + cpad + 11, cur_y + 25, 20, 20}, t.accent_hover)

	tx := x + pad + cpad + 54
	tw := iw - cpad * 2 - 54
	name_s := fmt.bprintf(app.agents.prof_name_buf[:], "%s  [AI]", truncate_preview(dname, 20))
	add_label(app, c, ID_AG_PROF_NAME, "agent_profile.name", name_s, {tx, cur_y + 10, tw, 20}, {
		box = .None, color = t.text_primary, font_size = 14, align = .Left, valign = .Middle, inset = 0,
	})
	hdl_s := fmt.bprintf(app.agents.prof_handle_buf[:], "@%s", truncate_preview(hdl, 24))
	add_label(app, c, ID_AG_PROF_HANDLE, "agent_profile.handle", hdl_s, {tx, cur_y + 30, tw - 76, 17}, {
		box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})

	status_txt := "Active"
	status_col := t.online_green
	if is_revoked {
		status_txt = "Revoked"
		status_col = t.danger
	} else if is_paused {
		status_txt = "Paused"
		status_col = t.amber_star
	} else if has_live {
		status_txt = "Working"
		status_col = t.accent_hover
	}
	stat_s := fmt.bprintf(app.agents.prof_status_buf[:], "%s", status_txt)
	add_rect(app, c, ID_AG_PROF_STATUS_PILL, "agent_profile.status_pill", {x + pad + iw - cpad - 68, cur_y + 30, 68, 20}, t.bg_surface, status_col, 1, 10)
	add_label(app, c, ID_AG_PROF_STATUS_LBL, "agent_profile.status_lbl", stat_s, {x + pad + iw - cpad - 68, cur_y + 30, 68, 20}, {
		box = .None, color = status_col, font_size = 10, align = .Center, valign = .Middle, inset = 0,
	})
	cur_y += hdr_h + 10

	// Live working or Paused banner
	if is_paused {
		banner_s := fmt.bprintf(app.agents.prof_banner_buf[:], "Paused — agent will not respond or run automations.")
		add_rect(app, c, ID_AG_PROF_BANNER_BG, "agent_profile.paused_banner", {x + pad, cur_y, iw, 30}, t.bg_surface, t.amber_star, 1, 7)
		add_label(app, c, ID_AG_PROF_BANNER_LBL, "agent_profile.paused_lbl", banner_s, {x + pad + 10, cur_y + 4, iw - 20, 22}, {
			box = .None, color = t.amber_star, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		cur_y += 38
	} else if has_live && live_line != "" {
		add_rect(app, c, ID_AG_PROF_BANNER_BG, "agent_profile.live_banner", {x + pad, cur_y, iw, 30}, t.accent_soft, t.accent, 1, 7)
		add_label(app, c, ID_AG_PROF_BANNER_LBL, "agent_profile.live_lbl", live_line, {x + pad + 10, cur_y + 4, iw - 20, 22}, {
			box = .None, color = t.text_primary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		cur_y += 38
	}

	// Metadata card: Owner, Autonomy, Send mode, Runtime, Model, Daily turn budget
	meta_h: f32 = 136
	add_rect(app, c, ID_AG_PROF_META_CARD, "agent_profile.meta_card", {x + pad, cur_y, iw, meta_h}, t.bg_card, t.border, 1, 9)
	owner_s := fmt.bprintf(app.agents.prof_owner_buf[:], "Owner:  %s", truncate_preview(owner_name, 28))
	auto_s := fmt.bprintf(app.agents.prof_auto_buf[:], "Autonomy:  %s", has_prof ? client.format_agent_autonomy(prof.autonomy) : "Only when asked")
	send_s := fmt.bprintf(app.agents.prof_send_buf[:], "Send mode:  %s", has_prof ? client.format_agent_send_mode(prof.send_mode) : "Draft for approval")
	rt_label := client.format_agent_runtime(has_prof ? prof.runtime : "hosted", client_name, context.temp_allocator)
	rt_s := fmt.bprintf(app.agents.prof_runtime_buf[:], "Runtime:  %s", truncate_preview(rt_label, 28))
	model_val := prof.model if (has_prof && prof.model != "") else "Workspace default"
	model_s := fmt.bprintf(app.agents.prof_model_buf[:], "Model:  %s", truncate_preview(model_val, 30))
	budget_val := "Unlimited"
	if has_prof {
		if b, has_b := prof.daily_turn_budget.?; has_b {
			budget_val = fmt.tprintf("%d turns / day", b)
		}
	}
	budget_s := fmt.bprintf(app.agents.prof_budget_buf[:], "Daily budget:  %s", budget_val)

	my := cur_y + 8
	add_label(app, c, ID_AG_PROF_META_OWNER, "agent_profile.owner", owner_s, {x + pad + cpad, my, ciw, 19}, {box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0})
	add_label(app, c, ID_AG_PROF_META_AUTO, "agent_profile.autonomy", auto_s, {x + pad + cpad, my + 20, ciw, 19}, {box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0})
	add_label(app, c, ID_AG_PROF_META_SEND, "agent_profile.send_mode", send_s, {x + pad + cpad, my + 40, ciw, 19}, {box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0})
	add_label(app, c, ID_AG_PROF_META_RUNTIME, "agent_profile.runtime", rt_s, {x + pad + cpad, my + 60, ciw, 19}, {box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0})
	add_label(app, c, ID_AG_PROF_META_MODEL, "agent_profile.model", model_s, {x + pad + cpad, my + 80, ciw, 19}, {box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0})
	add_label(app, c, ID_AG_PROF_META_BUDGET, "agent_profile.budget", budget_s, {x + pad + cpad, my + 100, ciw, 19}, {box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0})
	cur_y += meta_h + 12

	// Instructions section
	footer_y := y + h - 54
	add_label(app, c, ID_AG_PROF_INSTR_HDR, "agent_profile.instr_hdr", "ROLE & INSTRUCTIONS", {x + pad + 2, cur_y, iw - 4, 16}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cur_y += 20
	instr_txt := strings.trim_space(prof.instructions) if has_prof else ""
	if instr_txt == "" {
		instr_txt = "No instructions configured yet."
	}
	instr_s := fmt.bprintf(app.agents.prof_instr_buf[:], "%s", truncate_preview(instr_txt, 380))
	instr_h := clamp(f32(footer_y - cur_y - 110), 64, 140)
	add_rect(app, c, ID_AG_PROF_INSTR_CARD, "agent_profile.instr_card", {x + pad, cur_y, iw, instr_h}, t.bg_card, t.border, 1, 8)
	add_label(app, c, ID_AG_PROF_INSTR_BODY, "agent_profile.instr_body", instr_s, {x + pad + cpad - 16, cur_y + 8 - 12, ciw + 32, instr_h + 12}, {
		box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Top, inset = 0,
	}, rich = true)
	if c.wrap_n < MAX_WRAP {
		app.wrap_targets[c.wrap_n] = ID_AG_PROF_INSTR_BODY
		c.wrap_n += 1
	}
	cur_y += instr_h + 12

	// Allowed tools summary
	if cur_y + 76 <= footer_y {
		tools := client.effective_agent_allowed_tools(prof, context.temp_allocator)
		using_def := !has_prof || prof.allowed_tools == nil
		tools_hdr := fmt.bprintf(app.agents.prof_tools_hdr_buf[:], "ALLOWED TOOLS · %s", using_def ? "Safe defaults" : (len(tools) == 0 ? "All denied" : fmt.tprintf("Custom (%d)", len(tools))))
		add_label(app, c, ID_AG_PROF_TOOLS_HDR, "agent_profile.tools_hdr", tools_hdr, {x + pad + 2, cur_y, iw - 4, 16}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		cur_y += 20
		tools_list := strings.join(tools, ", ", context.temp_allocator) if len(tools) > 0 else "No tools enabled."
		tools_s := fmt.bprintf(app.agents.prof_tools_buf[:], "%s", truncate_preview(tools_list, 220))
		th := max(footer_y - cur_y - 12, 40)
		add_rect(app, c, ID_AG_PROF_TOOLS_CARD, "agent_profile.tools_card", {x + pad, cur_y, iw, th}, t.bg_card, t.border, 1, 8)
		add_label(app, c, ID_AG_PROF_TOOLS_BODY, "agent_profile.tools_body", tools_s, {x + pad + cpad - 16, cur_y + 8 - 12, ciw + 32, th + 12}, {
			box = .None, color = t.code_fg, font_size = 11, align = .Left, valign = .Top, inset = 0,
		}, rich = true)
		if c.wrap_n < MAX_WRAP {
			app.wrap_targets[c.wrap_n] = ID_AG_PROF_TOOLS_BODY
			c.wrap_n += 1
		}
	}

	// Footer actions: Message Agent + Agent Settings (for owner/admin)
	if !is_revoked {
		if can_manage {
			half := math.floor((iw - 8) / 2)
			add_button(app, c, ID_AG_PROF_MSG_BTN, "agent_profile.message", "Message Agent", {x + pad, footer_y, half, 36}, {
				fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_primary, corner_radius = 7, font_size = 12,
			})
			add_button(app, c, ID_AG_PROF_SETTINGS_BTN, "agent_profile.settings", "Agent Settings", {x + pad + half + 8, footer_y, iw - half - 8, 36}, {
				fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 7, font_size = 12,
			})
		} else {
			add_button(app, c, ID_AG_PROF_MSG_BTN, "agent_profile.message", "Message Agent", {x + pad, footer_y, iw, 36}, {
				fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 7, font_size = 12,
			})
		}
	}
}

// --- 3. Build Agent Settings Right Panel (Profile | Tools | Automations + Pause/Resume + Revoke) ---
build_agent_settings_panel :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w, h: f32) {
	t := app.theme
	pad: f32 = 14
	iw := w - pad * 2
	cpad: f32 = 12
	ciw := iw - cpad * 2
	cur_y := y + HEADER_H + 10

	aid := app.agents.settings_actor_id
	if aid == "" {
		return
	}
	sync_agent_settings_form_from_state(app)

	dname := aid
	hdl := aid
	is_revoked := false
	is_paused := false
	sync.mutex_lock(&app.client_state.mu)
	for a in app.client_state.actors {
		if a.id == aid {
			is_revoked = a.status == "revoked"
			if a.display_name != "" {
				dname = strings.clone(a.display_name, context.temp_allocator)
			}
			if a.handle != "" {
				hdl = strings.clone(a.handle, context.temp_allocator)
			}
			break
		}
	}
	if p, ok := app.client_state.agent_profiles_by_id[aid]; ok {
		is_paused = !p.enabled
	} else {
		is_paused = app.client_state.paused_agent_ids[aid]
	}
	sync.mutex_unlock(&app.client_state.mu)

	// 1. Agent Header & Pause / Revoke Controls
	hdr_h: f32 = app.agents.settings_confirm_rev ? 88 : 66
	add_rect(app, c, ID_AG_SET_HDR_CARD, "agent_settings.header", {x + pad, cur_y, iw, hdr_h}, t.bg_card, t.border, 1, 9)
	name_s := fmt.bprintf(app.agents.set_hdr_name_buf[:], "%s  @%s", truncate_preview(dname, 16), truncate_preview(hdl, 14))
	state_txt := "Revoked" if is_revoked else (is_paused ? "Paused" : "Active")
	state_col := t.danger if is_revoked else (t.amber_star if is_paused else t.online_green)
	state_s := fmt.bprintf(app.agents.set_hdr_state_buf[:], "Status: %s", state_txt)

	add_label(app, c, ID_AG_SET_HDR_NAME, "agent_settings.name", name_s, {x + pad + cpad, cur_y + 8, ciw, 18}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_AG_SET_HDR_STATE, "agent_settings.state", state_s, {x + pad + cpad, cur_y + 34, ciw - 150, 22}, {
		box = .None, color = state_col, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})

	if !is_revoked {
		if app.agents.settings_confirm_rev {
			add_button(app, c, ID_AG_SET_REVOKE_CONFIRM_BTN, "agent_settings.revoke_confirm", "Confirm Revoke", {x + pad + cpad, cur_y + 54, 128, 26}, {
				fill = t.danger, hover = t.danger, border = t.danger, text = {255, 255, 255, 255}, corner_radius = 6, font_size = 11,
			})
			add_button(app, c, ID_AG_SET_REVOKE_CANCEL_BTN, "agent_settings.revoke_cancel", "Cancel", {x + pad + cpad + 136, cur_y + 54, 72, 26}, {
				fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_secondary, corner_radius = 6, font_size = 11,
			})
		} else {
			rev_w: f32 = 64
			pause_w: f32 = 72
			rx := x + pad + iw - cpad
			add_button(app, c, ID_AG_SET_REVOKE_BTN, "agent_settings.revoke", "Revoke", {rx - rev_w, cur_y + 32, rev_w, 26}, {
				fill = t.bg_surface, hover = t.bg_hover, border = t.danger, text = t.danger, corner_radius = 6, font_size = 11,
			})
			add_button(app, c, ID_AG_SET_PAUSE_BTN, "agent_settings.pause", is_paused ? "Resume" : "Pause", {rx - rev_w - 6 - pause_w, cur_y + 32, pause_w, 26}, {
				fill = is_paused ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = is_paused ? t.accent : t.amber_star, text = is_paused ? t.text_primary : t.amber_star, corner_radius = 6, font_size = 11,
			})
		}
	}
	cur_y += hdr_h + 10

	// 2. Segmented Tab Bar: Profile | Tools | Automations
	tab_gap: f32 = 4
	tw3 := math.floor((iw - tab_gap * 2) / 3)
	p_sel := app.agents.settings_tab == .Profile
	tl_sel := app.agents.settings_tab == .Tools
	au_sel := app.agents.settings_tab == .Automations
	add_button(app, c, ID_AG_SET_TAB_PROFILE, "agent_settings.tab_profile", "Profile", {x + pad, cur_y, tw3, 28}, {
		fill = p_sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = p_sel ? t.accent : t.border, text = p_sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 12,
	})
	add_button(app, c, ID_AG_SET_TAB_TOOLS, "agent_settings.tab_tools", "Tools", {x + pad + tw3 + tab_gap, cur_y, tw3, 28}, {
		fill = tl_sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = tl_sel ? t.accent : t.border, text = tl_sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 12,
	})
	add_button(app, c, ID_AG_SET_TAB_AUTOS, "agent_settings.tab_autos", "Automations", {x + pad + (tw3 + tab_gap) * 2, cur_y, iw - (tw3 + tab_gap) * 2, 28}, {
		fill = au_sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = au_sel ? t.accent : t.border, text = au_sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 12,
	})
	cur_y += 36

	bottom_y := y + h - 12
	switch app.agents.settings_tab {
	case .Profile:
		build_agent_settings_profile_tab(app, c, x + pad, cur_y, iw, bottom_y, is_revoked)
	case .Tools:
		build_agent_settings_tools_tab(app, c, x + pad, cur_y, iw, bottom_y, is_revoked)
	case .Automations:
		build_agent_settings_automations_tab(app, c, x + pad, cur_y, iw, bottom_y, is_revoked)
	}
}

@(private = "file")
build_agent_settings_profile_tab :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w, bottom_y: f32, is_revoked: bool) {
	t := app.theme
	fy := y
	avail := bottom_y - y
	compact := avail < 410
	lbl_h: f32 = 14 if compact else 16
	lbl_step: f32 = 15 if compact else 18
	fld_h: f32 = 26 if compact else 32
	btn_h: f32 = 24 if compact else 28
	row_gap: f32 = 4 if compact else 8
	save_h: f32 = 32 if compact else 36
	// Fixed vertical consumption of all non-instructions rows + Save Profile button.
	fixed_h := lbl_step * 6 + fld_h * 2 + btn_h * 3 + row_gap * 5 + (save_h + 8)
	instr_h: f32 = clamp(avail - fixed_h, 30, 64) if compact else 64

	sync.mutex_lock(&app.job_mu)
	saving := app.agents.settings_saving
	sync.mutex_unlock(&app.job_mu)

	instr_lbl := "Role & Instructions (truncated — edit to replace)" if (app.agents.set_instr_truncated && !app.agents.set_instr_dirty) else "Role & Instructions"
	add_label(app, c, ID_AG_SET_INSTR_LBL, "agent_settings.instr_lbl", instr_lbl, {x, fy, w, lbl_h}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	fy += lbl_step
	add_el(app, c, {info = {id = ID_AG_SET_INSTR_FLD, role = "agent_settings.instr_input"}, kind = .Label, text = app.agents.set_instr_text, bounds = {x, fy, w, instr_h}})
	if c.wrap_n < MAX_WRAP {
		app.wrap_targets[c.wrap_n] = ID_AG_SET_INSTR_FLD
		c.wrap_n += 1
	}
	fy += instr_h + row_gap

	add_label(app, c, ID_AG_SET_MODEL_LBL, "agent_settings.model_lbl", "Model (blank = workspace default)", {x, fy, w, lbl_h}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	fy += lbl_step
	add_el(app, c, {info = {id = ID_AG_SET_MODEL_FLD, role = "agent_settings.model_input"}, kind = .Label, text = app.agents.set_model_text, bounds = {x, fy, w, fld_h}})
	fy += fld_h + row_gap

	// Autonomy
	add_label(app, c, ID_AG_SET_AUTO_LBL, "agent_settings.auto_lbl", "Autonomy", {x, fy, w, lbl_h}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	fy += lbl_step
	gap: f32 = 4
	w_ask := math.floor(w * 0.44)
	w_sug := math.floor((w - w_ask - gap * 2) * 0.55)
	w_act := w - w_ask - w_sug - gap * 2
	ask_sel := app.agents.set_autonomy == "on_request" || app.agents.set_autonomy == ""
	sug_sel := app.agents.set_autonomy == "suggest"
	act_sel := app.agents.set_autonomy == "act"
	add_button(app, c, ID_AG_SET_AUTO_ASK, "agent_settings.auto_ask", "Only when asked", {x, fy, w_ask, btn_h}, {
		fill = ask_sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = ask_sel ? t.accent : t.border, text = ask_sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 11,
	})
	add_button(app, c, ID_AG_SET_AUTO_SUG, "agent_settings.auto_suggest", "Suggest", {x + w_ask + gap, fy, w_sug, btn_h}, {
		fill = sug_sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = sug_sel ? t.accent : t.border, text = sug_sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 11,
	})
	add_button(app, c, ID_AG_SET_AUTO_ACT, "agent_settings.auto_act", "Act", {x + w_ask + w_sug + gap * 2, fy, w_act, btn_h}, {
		fill = act_sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = act_sel ? t.accent : t.border, text = act_sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 11,
	})
	fy += btn_h + row_gap

	// Send Mode
	add_label(app, c, ID_AG_SET_SEND_LBL, "agent_settings.send_lbl", "Send Mode", {x, fy, w, lbl_h}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	fy += lbl_step
	half := math.floor((w - 6) / 2)
	dr_sel := app.agents.set_send_mode != "direct"
	di_sel := app.agents.set_send_mode == "direct"
	add_button(app, c, ID_AG_SET_SEND_DRAFT, "agent_settings.send_draft", "Draft for approval", {x, fy, half, btn_h}, {
		fill = dr_sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = dr_sel ? t.accent : t.border, text = dr_sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 11,
	})
	add_button(app, c, ID_AG_SET_SEND_DIRECT, "agent_settings.send_direct", "Post directly", {x + half + 6, fy, w - half - 6, btn_h}, {
		fill = di_sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = di_sel ? t.accent : t.border, text = di_sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 11,
	})
	fy += btn_h + row_gap

	// Runtime
	add_label(app, c, ID_AG_SET_RT_LBL, "agent_settings.runtime_lbl", "Runtime", {x, fy, w, lbl_h}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	fy += lbl_step
	ho_sel := app.agents.set_runtime != "external"
	ex_sel := app.agents.set_runtime == "external"
	add_button(app, c, ID_AG_SET_RT_HOSTED, "agent_settings.rt_hosted", "Hosted", {x, fy, half, btn_h}, {
		fill = ho_sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = ho_sel ? t.accent : t.border, text = ho_sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 11,
	})
	add_button(app, c, ID_AG_SET_RT_EXT, "agent_settings.rt_external", "External (MCP)", {x + half + 6, fy, w - half - 6, btn_h}, {
		fill = ex_sel ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = ex_sel ? t.accent : t.border, text = ex_sel ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 11,
	})
	fy += btn_h + row_gap

	// Daily turn budget
	add_label(app, c, ID_AG_SET_BUDGET_LBL, "agent_settings.budget_lbl", "Daily Turn Budget (blank = unlimited)", {x, fy, w, lbl_h}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	fy += lbl_step
	add_el(app, c, {info = {id = ID_AG_SET_BUDGET_FLD, role = "agent_settings.budget_input"}, kind = .Label, text = app.agents.set_budget_text, bounds = {x, fy, w, fld_h}})
	fy += fld_h + (6 if compact else 10)

	if !is_revoked {
		save_y := max(fy, min(fy, bottom_y - save_h))
		add_button(app, c, ID_AG_SET_SAVE_BTN, "agent_settings.save", saving ? "Saving…" : "Save Profile", {x, save_y, w, save_h}, {
			fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 7, font_size = 13,
		})
	}
}

@(private = "file")
build_agent_settings_tools_tab :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w, bottom_y: f32, is_revoked: bool) {
	t := app.theme
	fy := y

	sync.mutex_lock(&app.job_mu)
	saving := app.agents.settings_saving
	sync.mutex_unlock(&app.job_mu)

	// Preset buttons: Safe defaults | Deny all
	half := math.floor((w - 6) / 2)
	add_button(app, c, ID_AG_SET_TOOLS_DEF_BTN, "agent_settings.tools_default", "Safe defaults (10)", {x, fy, half, 28}, {
		fill = app.agents.set_use_def_tools ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = app.agents.set_use_def_tools ? t.accent : t.border, text = t.text_primary, corner_radius = 6, font_size = 11,
	})
	add_button(app, c, ID_AG_SET_TOOLS_NONE_BTN, "agent_settings.tools_none", "Deny all", {x + half + 6, fy, w - half - 6, 28}, {
		fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.danger, corner_radius = 6, font_size = 11,
	})
	fy += 34

	enabled_n := 0
	for flag in app.agents.set_tool_flags {
		if flag {
			enabled_n += 1
		}
	}
	extra_n := app.agents.set_extra_tool_count
	sum_s: string
	if extra_n > 0 {
		sum_s = fmt.bprintf(app.agents.set_tools_sum_buf[:], "%d of %d tools (+%d custom) · Custom", enabled_n, len(client.AGENT_TOOL_OPTIONS), extra_n)
	} else {
		sum_s = fmt.bprintf(app.agents.set_tools_sum_buf[:], "%d of %d tools enabled%s", enabled_n, len(client.AGENT_TOOL_OPTIONS), app.agents.set_use_def_tools ? " · Safe default set" : " · Custom")
	}
	add_label(app, c, ID_AG_SET_TOOLS_SUMMARY, "agent_settings.tools_summary", sum_s, {x, fy, w, 16}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	fy += 20

	// 2-column grid of all 17 tools (9 rows * 30px = 270px; fits comfortably even on shorter windows).
	col_w := math.floor((w - 6) / 2)
	save_btn_y := bottom_y - 38
	for opt, i in client.AGENT_TOOL_OPTIONS {
		row := i / 2
		col := i % 2
		ty := fy + f32(row) * 30
		if ty + 26 > save_btn_y - 6 {
			break
		}
		on := app.agents.set_tool_flags[i]
		lbl := fmt.bprintf(app.agents.set_tool_lbl_bufs[i][:], "%s%s", on ? "✓ " : "○ ", truncate_preview(opt.label, 16))
		tx := x + f32(col) * (col_w + 6)
		add_button(app, c, ID_AG_SET_TOOL_BTN_BASE + dagda.Object_Id(i), "agent_settings.tool_toggle", lbl, {tx, ty, col_w, 26}, {
			fill = on ? t.accent_soft : t.bg_surface, hover = t.bg_hover, border = on ? t.accent : t.border, text = on ? t.text_primary : t.text_secondary, corner_radius = 6, font_size = 11, align = .Left, inset = 8,
		})
	}

	if !is_revoked {
		add_button(app, c, ID_AG_SET_TOOLS_SAVE_BTN, "agent_settings.tools_save", saving ? "Saving…" : "Save Allowed Tools", {x, save_btn_y, w, 36}, {
			fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 7, font_size = 13,
		})
	}
}

@(private = "file")
build_agent_settings_automations_tab :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w, bottom_y: f32, is_revoked: bool) {
	t := app.theme
	fy := y

	if !is_revoked {
		add_button(app, c, ID_AG_SET_AUTO_NEW_BTN, "agent_settings.auto_new", app.agents.auto_form_open ? "Hide Form" : "+ New Automation", {x, fy, w, 30}, {
			fill = app.agents.auto_form_open ? t.bg_surface : t.accent, hover = app.agents.auto_form_open ? t.bg_hover : t.accent_hover, border = app.agents.auto_form_open ? t.border : t.accent, text = app.agents.auto_form_open ? t.text_secondary : dagda.Color{255, 255, 255, 255}, corner_radius = 6, font_size = 12,
		})
		fy += 38
	}

	sync.mutex_lock(&app.client_state.mu)
	ch_names := make(map[string]string, len(app.client_state.channels) + 1, context.temp_allocator)
	first_pub_cid := ""
	for ch in app.client_state.channels {
		if ch.archived_at == 0 && (ch.kind == "public" || ch.kind == "private") {
			ch_names[ch.id] = strings.clone(ch.name, context.temp_allocator)
			if first_pub_cid == "" || ch.name == "general" {
				first_pub_cid = strings.clone(ch.id, context.temp_allocator)
			}
		}
	}
	sync.mutex_unlock(&app.client_state.mu)

	if app.agents.auto_ch_id == "" && first_pub_cid != "" {
		app.agents.auto_ch_id = ap_copy_into(app.agents.auto_ch_id_buf[:], first_pub_cid)
	}

	// Optional create/edit automation form
	if app.agents.auto_form_open && !is_revoked {
		form_h: f32 = 224
		cpad: f32 = 10
		ciw := w - cpad * 2
		add_rect(app, c, ID_AG_SET_AUTO_FORM_CARD, "agent_settings.auto_form", {x, fy, w, form_h}, t.bg_card, t.accent, 1, 8)
		iy := fy + 8

		half := math.floor((ciw - 6) / 2)
		add_label(app, c, ID_AG_SET_AUTO_SCHED_LBL, "agent_settings.auto_sched_lbl", "Cron Schedule", {x + cpad, iy, half, 15}, {box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0})
		add_label(app, c, ID_AG_SET_AUTO_TZ_LBL, "agent_settings.auto_tz_lbl", "Timezone", {x + cpad + half + 6, iy, ciw - half - 6, 15}, {box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0})
		iy += 17
		add_el(app, c, {info = {id = ID_AG_SET_AUTO_SCHED_FLD, role = "agent_settings.auto_sched_input"}, kind = .Label, text = app.agents.auto_sched_text, bounds = {x + cpad, iy, half, 30}})
		add_el(app, c, {info = {id = ID_AG_SET_AUTO_TZ_FLD, role = "agent_settings.auto_tz_input"}, kind = .Label, text = app.agents.auto_tz_text, bounds = {x + cpad + half + 6, iy, ciw - half - 6, 30}})
		iy += 36

		add_label(app, c, ID_AG_SET_AUTO_CH_LBL, "agent_settings.auto_ch_lbl", "Target Channel (click to cycle)", {x + cpad, iy, ciw, 15}, {box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0})
		iy += 17
		cur_cname := ch_names[app.agents.auto_ch_id]
		if cur_cname == "" {
			cur_cname = "Select channel…"
		}
		ch_lbl := fmt.bprintf(app.agents.auto_ch_btn_buf[:], "#%s  ▾", truncate_preview(cur_cname, 24))
		add_button(app, c, ID_AG_SET_AUTO_CH_CYCLE_BTN, "agent_settings.auto_ch_cycle", ch_lbl, {x + cpad, iy, ciw, 28}, {
			fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_primary, corner_radius = 6, font_size = 12, align = .Left, inset = 10,
		})
		iy += 34

		add_label(app, c, ID_AG_SET_AUTO_PROMPT_LBL, "agent_settings.auto_prompt_lbl", "Prompt", {x + cpad, iy, ciw, 15}, {box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0})
		iy += 17
		add_el(app, c, {info = {id = ID_AG_SET_AUTO_PROMPT_FLD, role = "agent_settings.auto_prompt_input"}, kind = .Label, text = app.agents.auto_prompt_text, bounds = {x + cpad, iy, ciw, 46}})
		if c.wrap_n < MAX_WRAP {
			app.wrap_targets[c.wrap_n] = ID_AG_SET_AUTO_PROMPT_FLD
			c.wrap_n += 1
		}
		iy += 54

		save_lbl := "Update Automation" if app.agents.auto_edit_id != "" else "Create Automation"
		add_button(app, c, ID_AG_SET_AUTO_SAVE_BTN, "agent_settings.auto_save", save_lbl, {x + cpad, iy, ciw - 76, 28}, {
			fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 6, font_size = 12,
		})
		add_button(app, c, ID_AG_SET_AUTO_CANCEL_BTN, "agent_settings.auto_cancel", "Cancel", {x + cpad + ciw - 70, iy, 70, 28}, {
			fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_secondary, corner_radius = 6, font_size = 11,
		})
		fy += form_h + 10
	}

	// Automations list (deep-clone into context.temp_allocator before unlocking auto_mu).
	sync.mutex_lock(&app.agents.auto_mu)
	loading := app.agents.auto_loading
	autos_snap := make([]protocol.Agent_Automation, len(app.agents.automations), context.temp_allocator)
	for au, i in app.agents.automations {
		autos_snap[i] = client.clone_agent_automation(au, context.temp_allocator)
	}
	sync.mutex_unlock(&app.agents.auto_mu)

	app.agents.auto_vis_count = 0
	if len(autos_snap) == 0 {
		empty_s := "Loading automations…" if loading else "No scheduled automations for this agent."
		add_label(app, c, ID_AG_SET_AUTO_EMPTY_LBL, "agent_settings.auto_empty", empty_s, {x + 2, fy, w - 4, 22}, {
			box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		return
	}

	row_h: f32 = 82
	for au in autos_snap {
		if app.agents.auto_vis_count >= MAX_VISIBLE_AUTOMATIONS || fy + row_h > bottom_y {
			break
		}
		slot := app.agents.auto_vis_count
		an := min(len(au.id), len(app.agents.auto_vis_ids[slot]))
		copy(app.agents.auto_vis_ids[slot][:an], au.id[:an])
		app.agents.auto_vis_lens[slot] = an
		app.agents.auto_vis_count += 1

		add_rect(app, c, ID_AG_SET_AUTO_CARD_BASE + dagda.Object_Id(slot), "agent_settings.auto_card", {x, fy, w, row_h}, t.bg_card, t.border, 1, 8)
		cname := ch_names[au.channel_id]
		if cname == "" {
			cname = au.channel_id
		}
		st_word := "Active" if au.enabled else "Paused"
		meta_s := fmt.bprintf(app.agents.auto_meta_bufs[slot][:], "%s (%s) · #%s · %s", au.schedule, au.timezone != "" ? au.timezone : "UTC", truncate_preview(cname, 12), st_word)
		pr_s := fmt.bprintf(app.agents.auto_prompt_bufs[slot][:], "%s", truncate_preview(au.prompt, 42))

		add_label(app, c, ID_AG_SET_AUTO_META_BASE + dagda.Object_Id(slot), "agent_settings.auto_meta", meta_s, {x + 10, fy + 6, w - 20, 18}, {
			box = .None, color = au.enabled ? t.text_primary : t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		add_label(app, c, ID_AG_SET_AUTO_PROMPT_BASE + dagda.Object_Id(slot), "agent_settings.auto_prompt", pr_s, {x + 10, fy + 25, w - 20, 18}, {
			box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})

		if !is_revoked {
			by := fy + 48
			bx := x + 10
			add_button(app, c, ID_AG_SET_AUTO_RUN_BASE + dagda.Object_Id(slot), "agent_settings.auto_run", "Run now", {bx, by, 68, 24}, {
				fill = t.accent_soft, hover = t.bg_hover, border = t.accent, text = t.text_primary, corner_radius = 6, font_size = 11,
			})
			add_button(app, c, ID_AG_SET_AUTO_TOGGLE_BASE + dagda.Object_Id(slot), "agent_settings.auto_toggle", au.enabled ? "Pause" : "Enable", {bx + 74, by, 58, 24}, {
				fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_secondary, corner_radius = 6, font_size = 11,
			})
			add_button(app, c, ID_AG_SET_AUTO_EDIT_BASE + dagda.Object_Id(slot), "agent_settings.auto_edit", "Edit", {bx + 138, by, 48, 24}, {
				fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_secondary, corner_radius = 6, font_size = 11,
			})
			add_button(app, c, ID_AG_SET_AUTO_DEL_BASE + dagda.Object_Id(slot), "agent_settings.auto_del", "Delete", {x + w - 64, by, 54, 24}, {
				fill = t.bg_surface, hover = t.bg_hover, border = t.danger, text = t.danger, corner_radius = 6, font_size = 11,
			})
		}
		fy += row_h + 8
	}
}

// --- Click & Text Handlers for Spawn, Profile & Settings Panels ---

handle_agent_panels_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	if handle_agent_cards_click(app, id) {
		return true
	}

	switch id {
	// Spawn Agent panel triggers & selectors
	case ID_SPAWN_OPEN_FULL_BTN:
		open_spawn_agent_panel(app)
		return true
	case ID_SPAWN_BACK_BTN:
		open_admin_panel(app, .Agents)
		return true
	case ID_SPAWN_AUTO_ASK_BTN:
		app.agents.spawn_autonomy = "on_request"
		return true
	case ID_SPAWN_AUTO_SUG_BTN:
		app.agents.spawn_autonomy = "suggest"
		return true
	case ID_SPAWN_AUTO_ACT_BTN:
		app.agents.spawn_autonomy = "act"
		return true
	case ID_SPAWN_SEND_DRAFT_BTN:
		app.agents.spawn_send_mode = "draft"
		return true
	case ID_SPAWN_SEND_DIRECT_BTN:
		app.agents.spawn_send_mode = "direct"
		return true

	// Agent Profile panel actions
	case ID_AG_PROF_MSG_BTN:
		if app.agents.profile_actor_id != "" {
			_ = cancel_editing_message(app, focus_composer = false)
			app.right_panel = .None
			enqueue_job(app, {kind = .Create_DM, str1 = app.agents.profile_actor_id})
		}
		return true
	case ID_AG_PROF_SETTINGS_BTN:
		if app.agents.profile_actor_id != "" {
			open_agent_settings_panel(app, app.agents.profile_actor_id, .Profile)
		}
		return true

	// Agent Settings tabs & header controls
	case ID_AG_SET_TAB_PROFILE:
		app.agents.settings_tab = .Profile
		return true
	case ID_AG_SET_TAB_TOOLS:
		app.agents.settings_tab = .Tools
		return true
	case ID_AG_SET_TAB_AUTOS:
		app.agents.settings_tab = .Automations
		if app.agents.settings_actor_id != "" {
			enqueue_job(app, {kind = .Load_Agent_Automations, str1 = app.agents.settings_actor_id})
		}
		return true
	case ID_AG_SET_PAUSE_BTN:
		return toggle_agent_paused_from_settings(app)
	case ID_AG_SET_REVOKE_BTN:
		app.agents.settings_confirm_rev = true
		return true
	case ID_AG_SET_REVOKE_CANCEL_BTN:
		app.agents.settings_confirm_rev = false
		return true
	case ID_AG_SET_REVOKE_CONFIRM_BTN:
		app.agents.settings_confirm_rev = false
		if app.agents.settings_actor_id != "" {
			hdl := ""
			sync.mutex_lock(&app.client_state.mu)
			for a in app.client_state.actors {
				if a.id == app.agents.settings_actor_id {
					hdl = strings.clone(a.handle, context.temp_allocator)
					break
				}
			}
			sync.mutex_unlock(&app.client_state.mu)
			enqueue_job(app, {kind = .Revoke_Actor, str1 = app.agents.settings_actor_id, str2 = hdl})
		}
		return true

	// Settings Profile selectors
	case ID_AG_SET_AUTO_ASK:
		app.agents.set_autonomy = "on_request"
		return true
	case ID_AG_SET_AUTO_SUG:
		app.agents.set_autonomy = "suggest"
		return true
	case ID_AG_SET_AUTO_ACT:
		app.agents.set_autonomy = "act"
		return true
	case ID_AG_SET_SEND_DRAFT:
		app.agents.set_send_mode = "draft"
		return true
	case ID_AG_SET_SEND_DIRECT:
		app.agents.set_send_mode = "direct"
		return true
	case ID_AG_SET_RT_HOSTED:
		app.agents.set_runtime = "hosted"
		return true
	case ID_AG_SET_RT_EXT:
		app.agents.set_runtime = "external"
		return true
	case ID_AG_SET_SAVE_BTN:
		return submit_agent_settings_profile(app)

	// Settings Tools presets & save
	case ID_AG_SET_TOOLS_DEF_BTN:
		app.agents.set_use_def_tools = true
		app.agents.set_extra_tool_count = 0
		for opt, i in client.AGENT_TOOL_OPTIONS {
			app.agents.set_tool_flags[i] = opt.default_safe
		}
		return true
	case ID_AG_SET_TOOLS_NONE_BTN:
		app.agents.set_use_def_tools = false
		app.agents.set_extra_tool_count = 0
		for i in 0 ..< len(app.agents.set_tool_flags) {
			app.agents.set_tool_flags[i] = false
		}
		return true
	case ID_AG_SET_TOOLS_SAVE_BTN:
		return submit_agent_settings_tools(app)

	// Settings Automations form controls
	case ID_AG_SET_AUTO_NEW_BTN:
		if app.agents.auto_form_open {
			app.agents.auto_form_open = false
			app.agents.auto_edit_id = ""
		} else {
			app.agents.auto_form_open = true
			app.agents.auto_edit_id = ""
			app.agents.auto_sched_text = ap_copy_into(app.agents.auto_sched_buf[:], "0 9 * * 1-5")
			app.agents.auto_tz_text = ap_copy_into(app.agents.auto_tz_buf[:], "UTC")
			app.agents.auto_prompt_text = ap_copy_into(app.agents.auto_prompt_buf[:], "")
			app.agents.auto_enabled = true
		}
		return true
	case ID_AG_SET_AUTO_CANCEL_BTN:
		app.agents.auto_form_open = false
		app.agents.auto_edit_id = ""
		return true
	case ID_AG_SET_AUTO_CH_CYCLE_BTN:
		cycle_automation_target_channel(app)
		return true
	case ID_AG_SET_AUTO_SAVE_BTN:
		return submit_agent_automation_form(app)
	}

	// Spawn Agent channel toggle chips
	if id >= ID_SPAWN_CH_BTN_BASE && id < ID_SPAWN_CH_BTN_BASE + dagda.Object_Id(app.agents.spawn_ch_count) {
		slot := int(id - ID_SPAWN_CH_BTN_BASE)
		app.agents.spawn_ch_selected[slot] = !app.agents.spawn_ch_selected[slot]
		return true
	}

	// Admin Agents tab: Settings & Inspect buttons
	if id >= ID_ADMIN_AGENT_SETTINGS_BASE && id < ID_ADMIN_AGENT_SETTINGS_BASE + dagda.Object_Id(app.admin_agent_count) {
		idx := int(id - ID_ADMIN_AGENT_SETTINGS_BASE)
		aid := app.admin_agent_ids[idx]
		if aid != "" {
			open_agent_settings_panel(app, aid, .Profile)
			return true
		}
	}
	if id >= ID_ADMIN_AGENT_INSPECT_BASE && id < ID_ADMIN_AGENT_INSPECT_BASE + dagda.Object_Id(app.admin_agent_count) {
		idx := int(id - ID_ADMIN_AGENT_INSPECT_BASE)
		aid := app.admin_agent_ids[idx]
		if aid != "" {
			open_agent_profile_panel(app, aid)
			return true
		}
	}

	// Channel Details Agents group inspect buttons
	if id >= ID_CH_DET_AGENT_INSPECT_BASE && id < ID_CH_DET_AGENT_INSPECT_BASE + dagda.Object_Id(app.agents.ch_agent_count) {
		idx := int(id - ID_CH_DET_AGENT_INSPECT_BASE)
		aid := string(app.agents.ch_agent_ids[idx][:app.agents.ch_agent_lens[idx]])
		if aid != "" {
			open_agent_profile_panel(app, aid)
			return true
		}
	}

	// Settings Tools individual tool toggles
	if id >= ID_AG_SET_TOOL_BTN_BASE && id < ID_AG_SET_TOOL_BTN_BASE + dagda.Object_Id(len(client.AGENT_TOOL_OPTIONS)) {
		idx := int(id - ID_AG_SET_TOOL_BTN_BASE)
		app.agents.set_tool_flags[idx] = !app.agents.set_tool_flags[idx]
		// Check if flags still match safe defaults (only if no preserved extra tools exist).
		matches_def := app.agents.set_extra_tool_count == 0
		if matches_def {
			for opt, k in client.AGENT_TOOL_OPTIONS {
				if app.agents.set_tool_flags[k] != opt.default_safe {
					matches_def = false
					break
				}
			}
		}
		app.agents.set_use_def_tools = matches_def
		return true
	}

	// Settings Automations list row actions
	if id >= ID_AG_SET_AUTO_RUN_BASE && id < ID_AG_SET_AUTO_RUN_BASE + dagda.Object_Id(app.agents.auto_vis_count) {
		slot := int(id - ID_AG_SET_AUTO_RUN_BASE)
		auto_id := string(app.agents.auto_vis_ids[slot][:app.agents.auto_vis_lens[slot]])
		if auto_id != "" {
			enqueue_job(app, {kind = .Run_Agent_Automation, str1 = auto_id})
			return true
		}
	}
	if id >= ID_AG_SET_AUTO_TOGGLE_BASE && id < ID_AG_SET_AUTO_TOGGLE_BASE + dagda.Object_Id(app.agents.auto_vis_count) {
		slot := int(id - ID_AG_SET_AUTO_TOGGLE_BASE)
		auto_id := string(app.agents.auto_vis_ids[slot][:app.agents.auto_vis_lens[slot]])
		if auto_id != "" {
			cur_enabled := true
			sync.mutex_lock(&app.agents.auto_mu)
			for au in app.agents.automations {
				if au.id == auto_id {
					cur_enabled = au.enabled
					break
				}
			}
			sync.mutex_unlock(&app.agents.auto_mu)
			enqueue_job(app, {kind = .Update_Agent_Automation, str1 = auto_id, flag = !cur_enabled, num = 1})
			return true
		}
	}
	if id >= ID_AG_SET_AUTO_EDIT_BASE && id < ID_AG_SET_AUTO_EDIT_BASE + dagda.Object_Id(app.agents.auto_vis_count) {
		slot := int(id - ID_AG_SET_AUTO_EDIT_BASE)
		auto_id := string(app.agents.auto_vis_ids[slot][:app.agents.auto_vis_lens[slot]])
		if auto_id != "" {
			sync.mutex_lock(&app.agents.auto_mu)
			for au in app.agents.automations {
				if au.id == auto_id {
					app.agents.auto_edit_id = ap_copy_into(app.agents.auto_edit_id_buf[:], au.id)
					app.agents.auto_sched_text = ap_copy_into(app.agents.auto_sched_buf[:], au.schedule)
					app.agents.auto_tz_text = ap_copy_into(app.agents.auto_tz_buf[:], au.timezone != "" ? au.timezone : "UTC")
					app.agents.auto_ch_id = ap_copy_into(app.agents.auto_ch_id_buf[:], au.channel_id)
					app.agents.auto_prompt_text = ap_copy_into(app.agents.auto_prompt_buf[:], au.prompt)
					app.agents.auto_enabled = au.enabled
					app.agents.auto_form_open = true
					break
				}
			}
			sync.mutex_unlock(&app.agents.auto_mu)
			return true
		}
	}
	if id >= ID_AG_SET_AUTO_DEL_BASE && id < ID_AG_SET_AUTO_DEL_BASE + dagda.Object_Id(app.agents.auto_vis_count) {
		slot := int(id - ID_AG_SET_AUTO_DEL_BASE)
		auto_id := string(app.agents.auto_vis_ids[slot][:app.agents.auto_vis_lens[slot]])
		if auto_id != "" {
			enqueue_job(app, {kind = .Delete_Agent_Automation, str1 = auto_id})
			return true
		}
	}

	return false
}

handle_agent_panels_text_commit :: proc(app: ^Desktop_App, id: dagda.Object_Id, new_text: string) -> bool {
	switch id {
	case ID_DRAFT_EDIT_FLD:
		app.agents.draft_edit_text = ap_copy_into(app.agents.draft_edit_buf[:], new_text)
		return true
	case ID_SPAWN_INSTR_FLD:
		app.agents.spawn_instr_text = ap_copy_into(app.agents.spawn_instr_buf[:], new_text)
		return true
	case ID_AG_SET_INSTR_FLD:
		if new_text != app.agents.set_instr_text {
			app.agents.set_instr_dirty = true
			app.agents.set_instr_truncated = false
		}
		app.agents.set_instr_text = ap_copy_into(app.agents.set_instr_buf[:], new_text)
		return true
	case ID_AG_SET_MODEL_FLD:
		app.agents.set_model_text = ap_copy_into(app.agents.set_model_buf[:], new_text)
		return true
	case ID_AG_SET_BUDGET_FLD:
		app.agents.set_budget_text = ap_copy_into(app.agents.set_budget_buf[:], new_text)
		return true
	case ID_AG_SET_AUTO_SCHED_FLD:
		app.agents.auto_sched_text = ap_copy_into(app.agents.auto_sched_buf[:], new_text)
		return true
	case ID_AG_SET_AUTO_TZ_FLD:
		app.agents.auto_tz_text = ap_copy_into(app.agents.auto_tz_buf[:], new_text)
		return true
	case ID_AG_SET_AUTO_PROMPT_FLD:
		app.agents.auto_prompt_text = ap_copy_into(app.agents.auto_prompt_buf[:], new_text)
		return true
	}
	return false
}

handle_agent_panels_before_commit :: proc(app: ^Desktop_App, prop: sdlhost.Text_Edit_Proposal) -> (sdlhost.Text_Edit_Decision, bool) {
	if prop.source == .Return {
		switch prop.field_id {
		case ID_AG_SET_MODEL_FLD:
			app.agents.set_model_text = ap_copy_into(app.agents.set_model_buf[:], prop.current_text)
			_ = submit_agent_settings_profile(app)
			return {kind = .Refuse}, true
		case ID_AG_SET_BUDGET_FLD:
			app.agents.set_budget_text = ap_copy_into(app.agents.set_budget_buf[:], prop.current_text)
			_ = submit_agent_settings_profile(app)
			return {kind = .Refuse}, true
		case ID_AG_SET_AUTO_SCHED_FLD:
			app.agents.auto_sched_text = ap_copy_into(app.agents.auto_sched_buf[:], prop.current_text)
			_ = submit_agent_automation_form(app)
			return {kind = .Refuse}, true
		case ID_AG_SET_AUTO_TZ_FLD:
			app.agents.auto_tz_text = ap_copy_into(app.agents.auto_tz_buf[:], prop.current_text)
			_ = submit_agent_automation_form(app)
			return {kind = .Refuse}, true
		}
	}
	return {}, false
}

toggle_agent_paused_from_settings :: proc(app: ^Desktop_App) -> bool {
	aid := app.agents.settings_actor_id
	if aid == "" {
		return false
	}
	is_paused := false
	sync.mutex_lock(&app.client_state.mu)
	if p, ok := app.client_state.agent_profiles_by_id[aid]; ok {
		is_paused = !p.enabled
	} else {
		is_paused = app.client_state.paused_agent_ids[aid]
	}
	sync.mutex_unlock(&app.client_state.mu)
	// num == 2 encodes a pause/resume-only profile patch (flag = new enabled value).
	enqueue_job(app, {kind = .Update_Agent_Profile, str1 = aid, flag = is_paused, num = 2})
	return true
}

submit_agent_settings_profile :: proc(app: ^Desktop_App) -> bool {
	aid := app.agents.settings_actor_id
	if aid == "" {
		return false
	}
	budget_raw := strings.trim_space(app.agents.set_budget_text)
	budget_num: i64 = -1 // -1 means null (unlimited)
	if budget_raw != "" {
		v, ok := strconv.parse_int(budget_raw)
		if !ok || v < 0 {
			set_status_banner(app, "Daily turn budget must be a non-negative number (or blank)")
			return true
		}
		budget_num = i64(v)
	}

	sync.mutex_lock(&app.job_mu)
	app.agents.settings_saving = true
	sync.mutex_unlock(&app.job_mu)
	// num == 0 encodes full profile tab save; flag = set_instr_dirty (only send instructions when edited).
	job := Net_Job{
		kind = .Update_Agent_Profile,
		str1 = aid,
		str2 = strings.trim_space(app.agents.set_instr_text) if app.agents.set_instr_dirty else "",
		str3 = strings.trim_space(app.agents.set_model_text),
		flag = app.agents.set_instr_dirty,
		num  = 0,
	}
	job.att_ids[0] = app.agents.set_autonomy if app.agents.set_autonomy != "" else "on_request"
	job.att_ids[1] = app.agents.set_send_mode if app.agents.set_send_mode != "" else "draft"
	job.att_ids[2] = app.agents.set_runtime if app.agents.set_runtime != "" else "hosted"
	job.att_ids[3] = fmt.tprintf("%d", budget_num)
	job.att_count = 4
	enqueue_job(app, job)
	return true
}

submit_agent_settings_tools :: proc(app: ^Desktop_App) -> bool {
	aid := app.agents.settings_actor_id
	if aid == "" {
		return false
	}
	sync.mutex_lock(&app.job_mu)
	app.agents.settings_saving = true
	sync.mutex_unlock(&app.job_mu)
	// num == 1 encodes allowed_tools save; flag = use_default (null), str2 = comma-separated tool IDs.
	tools := make([dynamic]string, 0, len(client.AGENT_TOOL_OPTIONS) + app.agents.set_extra_tool_count, context.temp_allocator)
	for opt, i in client.AGENT_TOOL_OPTIONS {
		if app.agents.set_tool_flags[i] {
			append(&tools, opt.id)
		}
	}
	for k in 0 ..< app.agents.set_extra_tool_count {
		extra := string(app.agents.set_extra_tools[k][:app.agents.set_extra_tool_lens[k]])
		if extra != "" {
			append(&tools, extra)
		}
	}
	joined := strings.join(tools[:], ",", context.temp_allocator)
	enqueue_job(app, {
		kind = .Update_Agent_Profile,
		str1 = aid,
		str2 = joined,
		flag = app.agents.set_use_def_tools,
		num  = 1,
	})
	return true
}

cycle_automation_target_channel :: proc(app: ^Desktop_App) {
	sync.mutex_lock(&app.client_state.mu)
	defer sync.mutex_unlock(&app.client_state.mu)
	cids := make([dynamic]string, 0, len(app.client_state.channels), context.temp_allocator)
	for ch in app.client_state.channels {
		if ch.archived_at == 0 && (ch.kind == "public" || ch.kind == "private") {
			append(&cids, ch.id)
		}
	}
	if len(cids) == 0 {
		return
	}
	cur_idx := -1
	for cid, i in cids {
		if cid == app.agents.auto_ch_id {
			cur_idx = i
			break
		}
	}
	next_cid := cids[(cur_idx + 1) % len(cids)]
	app.agents.auto_ch_id = ap_copy_into(app.agents.auto_ch_id_buf[:], next_cid)
}

submit_agent_automation_form :: proc(app: ^Desktop_App) -> bool {
	aid := app.agents.settings_actor_id
	if aid == "" {
		return false
	}
	sched := strings.trim_space(app.agents.auto_sched_text)
	tz := strings.trim_space(app.agents.auto_tz_text)
	if tz == "" {
		tz = "UTC"
	}
	prompt := strings.trim_space(app.agents.auto_prompt_text)
	cid := app.agents.auto_ch_id
	if sched == "" || prompt == "" || cid == "" {
		set_status_banner(app, "Enter schedule, target channel, and prompt")
		return true
	}

	if app.agents.auto_edit_id != "" {
		job := Net_Job{
			kind = .Update_Agent_Automation,
			str1 = app.agents.auto_edit_id,
			str2 = sched,
			str3 = prompt,
			flag = app.agents.auto_enabled,
			num  = 0,
		}
		job.att_ids[0] = tz
		job.att_ids[1] = cid
		job.att_count = 2
		enqueue_job(app, job)
	} else {
		job := Net_Job{
			kind = .Create_Agent_Automation,
			str1 = aid,
			str2 = sched,
			str3 = prompt,
			flag = app.agents.auto_enabled,
		}
		job.att_ids[0] = tz
		job.att_ids[1] = cid
		job.att_count = 2
		enqueue_job(app, job)
	}
	app.agents.auto_form_open = false
	app.agents.auto_edit_id = ""
	return true
}

// --- Worker Handlers for Agent Profiles, Extended Spawn & Automations ---

worker_create_agent_full :: proc(app: ^Desktop_App, job: ^Net_Job) {
	autonomy := job.att_ids[0] if job.att_count > 0 && job.att_ids[0] != "" else "on_request"
	send_mode := job.att_ids[1] if job.att_count > 1 && job.att_ids[1] != "" else "draft"
	cids_csv := job.att_ids[2] if job.att_count > 2 else ""

	res, err := client.api_create_agent_full(&app.api, app.api.workspace_id, {
		handle       = job.str1,
		display_name = job.str2,
		instructions = job.str3,
		autonomy     = autonomy,
		send_mode    = send_mode,
	})
	sync.mutex_lock(&app.job_mu)
	app.agent_spawning = false
	sync.mutex_unlock(&app.job_mu)

	if err != "" {
		set_status_banner(app, "Agent spawn failed: %s", err)
		_ = sdlhost.request_rebuild(app.rebuild_handle)
		return
	}

	// Join selected channels
	joined_names := make([dynamic]string, 0, 8, context.temp_allocator)
	if cids_csv != "" {
		parts := strings.split(cids_csv, ",", context.temp_allocator)
		for raw_cid in parts {
			cid := strings.trim_space(raw_cid)
			if cid == "" {
				continue
			}
			if merr := client.api_add_channel_member(&app.api, cid, res.actor.id, "member"); merr == "" {
				cname := cid
				sync.mutex_lock(&app.client_state.mu)
				for ch in app.client_state.channels {
					if ch.id == cid {
						cname = strings.clone(ch.name, context.temp_allocator)
						break
					}
				}
				sync.mutex_unlock(&app.client_state.mu)
				append(&joined_names, fmt.tprintf("#%s", cname))
			}
		}
	}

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
	if res.profile.actor_id != "" {
		client.state_set_agent_profile(&app.client_state, res.profile)
	}
	client.free_agent_profile(res.profile)

	// Store one-time bearer token in memory (never log) & joined channel summary under job_mu.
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
	if len(joined_names) > 0 {
		app.agents.spawn_joined_summary = {}
		_ = fmt.bprintf(app.agents.spawn_joined_summary[:], "Joined: %s", strings.join(joined_names[:], ", ", context.temp_allocator))
	} else {
		app.agents.spawn_joined_summary = {}
	}
	sync.mutex_unlock(&app.job_mu)
	if len(res.token) > 0 {
		delete(res.token)
	}

	if len(joined_names) > 0 {
		set_status_banner(app, "Spawned @%s and added to %d channel(s)", res.actor.handle, len(joined_names))
	} else {
		set_status_banner(app, "Spawned AI agent @%s", res.actor.handle)
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_load_agent_profile :: proc(app: ^Desktop_App, actor_id: string) {
	if actor_id == "" {
		return
	}
	prof, err := client.api_get_agent_profile(&app.api, actor_id, context.temp_allocator)
	if err == "" && prof.actor_id != "" {
		client.state_set_agent_profile(&app.client_state, prof)
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_update_agent_profile :: proc(app: ^Desktop_App, job: ^Net_Job) {
	patch: client.Agent_Profile_Patch
	if job.num == 2 {
		// Pause / Resume toggle
		patch.has_enabled = true
		patch.enabled = job.flag
	} else if job.num == 1 {
		// Allowed tools update
		patch.has_allowed_tools = true
		if job.flag {
			patch.allowed_tools_null = true
		} else {
			tools := make([dynamic]string, 0, 24, context.temp_allocator)
			if job.str2 != "" {
				for part in strings.split(job.str2, ",", context.temp_allocator) {
					trimmed := strings.trim_space(part)
					if trimmed != "" {
						append(&tools, trimmed)
					}
				}
			}
			patch.allowed_tools = tools[:]
		}
	} else {
		// Full profile update: only patch instructions when user explicitly modified them.
		if job.flag {
			patch.has_instructions = true
			patch.instructions = job.str2
		}
		patch.has_model = true
		patch.model = job.str3
		patch.has_autonomy = true
		patch.autonomy = job.att_ids[0] if job.att_count > 0 else "on_request"
		patch.has_send_mode = true
		patch.send_mode = job.att_ids[1] if job.att_count > 1 else "draft"
		patch.has_runtime = true
		patch.runtime = job.att_ids[2] if job.att_count > 2 else "hosted"
		patch.has_daily_turn_budget = true
		if job.att_count > 3 {
			bv, ok := strconv.parse_int(job.att_ids[3])
			if ok && bv >= 0 {
				patch.daily_turn_budget = i32(bv)
			} else {
				patch.daily_turn_budget_null = true
			}
		} else {
			patch.daily_turn_budget_null = true
		}
	}

	prof, err := client.api_update_agent_profile(&app.api, job.str1, patch, context.temp_allocator)
	sync.mutex_lock(&app.job_mu)
	app.agents.settings_saving = false
	sync.mutex_unlock(&app.job_mu)
	if err != "" {
		set_status_banner(app, "Agent update failed: %s", err)
	} else {
		client.state_set_agent_profile(&app.client_state, prof)
		if job.num == 2 {
			set_status_banner(app, prof.enabled ? "Agent resumed" : "Agent paused")
		} else if job.num == 1 {
			set_status_banner(app, "Saved allowed tools")
		} else {
			set_status_banner(app, "Saved agent profile")
		}
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_load_agent_automations :: proc(app: ^Desktop_App, actor_id: string) {
	sync.mutex_lock(&app.agents.auto_mu)
	app.agents.auto_loading = true
	sync.mutex_unlock(&app.agents.auto_mu)

	items, err := client.api_list_automations(&app.api, app.api.workspace_id, actor_id, context.temp_allocator)
	sync.mutex_lock(&app.agents.auto_mu)
	app.agents.auto_loading = false
	if err == "" {
		for old in app.agents.automations {
			client.free_agent_automation(old)
		}
		clear(&app.agents.automations)
		for it in items {
			append(&app.agents.automations, client.clone_agent_automation(it))
		}
	}
	sync.mutex_unlock(&app.agents.auto_mu)
	if err != "" {
		set_status_banner(app, "Failed to load automations: %s", err)
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_create_agent_automation :: proc(app: ^Desktop_App, job: ^Net_Job) {
	tz := job.att_ids[0] if job.att_count > 0 && job.att_ids[0] != "" else "UTC"
	cid := job.att_ids[1] if job.att_count > 1 else ""
	auto, err := client.api_create_automation(&app.api, app.api.workspace_id, {
		agent_actor_id = job.str1,
		schedule       = job.str2,
		timezone       = tz,
		channel_id     = cid,
		prompt         = job.str3,
		enabled        = job.flag,
	}, context.temp_allocator)
	if err != "" {
		set_status_banner(app, "Create automation failed: %s", err)
	} else {
		sync.mutex_lock(&app.agents.auto_mu)
		append(&app.agents.automations, client.clone_agent_automation(auto))
		sync.mutex_unlock(&app.agents.auto_mu)
		set_status_banner(app, "Automation created")
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_update_agent_automation :: proc(app: ^Desktop_App, job: ^Net_Job) {
	patch: client.Automation_Patch_Input
	if job.num == 1 {
		patch.has_enabled = true
		patch.enabled = job.flag
	} else {
		patch.has_schedule = true
		patch.schedule = job.str2
		patch.has_prompt = true
		patch.prompt = job.str3
		patch.has_enabled = true
		patch.enabled = job.flag
		if job.att_count > 0 && job.att_ids[0] != "" {
			patch.has_timezone = true
			patch.timezone = job.att_ids[0]
		}
		if job.att_count > 1 && job.att_ids[1] != "" {
			patch.has_channel_id = true
			patch.channel_id = job.att_ids[1]
		}
	}
	updated, err := client.api_update_automation(&app.api, job.str1, patch, context.temp_allocator)
	if err != "" {
		set_status_banner(app, "Update automation failed: %s", err)
	} else {
		sync.mutex_lock(&app.agents.auto_mu)
		for &au in app.agents.automations {
			if au.id == updated.id {
				client.free_agent_automation(au)
				au = client.clone_agent_automation(updated)
				break
			}
		}
		sync.mutex_unlock(&app.agents.auto_mu)
		set_status_banner(app, "Automation updated")
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_delete_agent_automation :: proc(app: ^Desktop_App, automation_id: string) {
	if err := client.api_delete_automation(&app.api, automation_id); err != "" {
		set_status_banner(app, "Delete automation failed: %s", err)
	} else {
		sync.mutex_lock(&app.agents.auto_mu)
		for au, idx in app.agents.automations {
			if au.id == automation_id {
				client.free_agent_automation(au)
				ordered_remove(&app.agents.automations, idx)
				break
			}
		}
		sync.mutex_unlock(&app.agents.auto_mu)
		set_status_banner(app, "Automation deleted")
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_run_agent_automation :: proc(app: ^Desktop_App, automation_id: string) {
	res, err := client.api_run_automation_now(&app.api, automation_id, context.temp_allocator)
	if err != "" {
		set_status_banner(app, "Run automation failed: %s", err)
	} else {
		sync.mutex_lock(&app.agents.auto_mu)
		for &au in app.agents.automations {
			if au.id == res.automation.id {
				client.free_agent_automation(au)
				au = client.clone_agent_automation(res.automation)
				break
			}
		}
		sync.mutex_unlock(&app.agents.auto_mu)
		set_status_banner(app, "Automation dispatched")
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}
