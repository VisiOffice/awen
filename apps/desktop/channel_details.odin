package main

import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

// #32 Channel Details & Per-Channel Notification Menu
// Reserved Object_Id range: 3_000 .. 3_199 (strictly owned by this file).

MAX_CH_DET_MEMBERS_STORED :: 64
MAX_CH_DET_VISIBLE_ROWS   :: 16
MAX_CH_DET_ADD_ROWS       :: 8

// Header buttons & anchored Notification Menu popover (3_000 .. 3_009).
ID_CH_DET_HDR_BTN             :: dagda.Object_Id(3_000)
ID_CH_DET_NOTIF_BTN           :: dagda.Object_Id(3_001)
ID_CH_DET_NOTIF_POP           :: dagda.Object_Id(3_002)
ID_CH_DET_NOTIF_HDR           :: dagda.Object_Id(3_003)
ID_CH_DET_NOTIF_OPT_ALL       :: dagda.Object_Id(3_004)
ID_CH_DET_NOTIF_OPT_MNT       :: dagda.Object_Id(3_005)
ID_CH_DET_NOTIF_OPT_MUT       :: dagda.Object_Id(3_006)

// Channel Details right-panel static controls (3_010 .. 3_059).
ID_CH_DET_SETTINGS_CARD       :: dagda.Object_Id(3_010)
ID_CH_DET_NAME_LBL            :: dagda.Object_Id(3_011)
ID_CH_DET_NAME_FLD            :: dagda.Object_Id(3_012)
ID_CH_DET_TOPIC_LBL           :: dagda.Object_Id(3_013)
ID_CH_DET_TOPIC_FLD           :: dagda.Object_Id(3_014)
ID_CH_DET_SAVE_BTN            :: dagda.Object_Id(3_015)
ID_CH_DET_DM_INFO_CARD        :: dagda.Object_Id(3_016)
ID_CH_DET_DM_INFO_TITLE       :: dagda.Object_Id(3_017)
ID_CH_DET_DM_INFO_SUB         :: dagda.Object_Id(3_018)

ID_CH_DET_NOTIF_CARD          :: dagda.Object_Id(3_020)
ID_CH_DET_NOTIF_TITLE         :: dagda.Object_Id(3_021)
ID_CH_DET_NOTIF_ALL_BTN       :: dagda.Object_Id(3_022)
ID_CH_DET_NOTIF_MNT_BTN       :: dagda.Object_Id(3_023)
ID_CH_DET_NOTIF_MUT_BTN       :: dagda.Object_Id(3_024)
ID_CH_DET_NOTIF_DESC          :: dagda.Object_Id(3_025)

ID_CH_DET_MEM_HDR             :: dagda.Object_Id(3_030)
ID_CH_DET_ADD_TOGGLE_BTN      :: dagda.Object_Id(3_031)
ID_CH_DET_MEM_EMPTY_LBL       :: dagda.Object_Id(3_032)
ID_CH_DET_ADD_CARD            :: dagda.Object_Id(3_033)
ID_CH_DET_ADD_TITLE           :: dagda.Object_Id(3_034)
ID_CH_DET_ADD_EMPTY_LBL       :: dagda.Object_Id(3_035)
ID_CH_DET_MEM_MORE_LBL        :: dagda.Object_Id(3_036)

ID_CH_DET_FOOTER_DIV          :: dagda.Object_Id(3_040)
ID_CH_DET_ARCHIVE_BTN         :: dagda.Object_Id(3_041)
ID_CH_DET_ARCHIVE_HINT        :: dagda.Object_Id(3_042)
ID_CH_DET_UNARCHIVE_UNDO_CARD :: dagda.Object_Id(3_043)
ID_CH_DET_UNARCHIVE_UNDO_LBL  :: dagda.Object_Id(3_044)
ID_CH_DET_UNARCHIVE_UNDO_BTN  :: dagda.Object_Id(3_045)

// Dynamic channel member rows (3_060 .. 3_139).
ID_CH_DET_MEM_CARD_BASE       :: dagda.Object_Id(3_060) // 3_060..3_075
ID_CH_DET_MEM_NAME_BASE       :: dagda.Object_Id(3_080) // 3_080..3_095
ID_CH_DET_MEM_META_BASE       :: dagda.Object_Id(3_100) // 3_100..3_115
ID_CH_DET_MEM_REMOVE_BASE     :: dagda.Object_Id(3_120) // 3_120..3_135

// Dynamic add-member picker rows (3_140 .. 3_179).
ID_CH_DET_ADD_ROW_BASE        :: dagda.Object_Id(3_140) // 3_140..3_147
ID_CH_DET_ADD_NAME_BASE       :: dagda.Object_Id(3_150) // 3_150..3_157
ID_CH_DET_ADD_BTN_BASE        :: dagda.Object_Id(3_160) // 3_160..3_167

// Fixed-buffer member snapshot entry (zero heap allocations, safe across rebuilds).
Channel_Member_Entry :: struct {
	id_buf:       [64]u8,
	id_len:       int,
	handle_buf:   [64]u8,
	handle_len:   int,
	name_buf:     [96]u8,
	name_len:     int,
	kind_buf:     [16]u8,
	kind_len:     int,
	role_buf:     [24]u8,
	role_len:     int,
}

Channel_Details_State :: struct {
	// Rename & topic edit fields (host-thread owned).
	name_text:                string,
	name_buf:                 [96]u8,
	topic_text:               string,
	topic_buf:                [256]u8,
	synced_ch_id:             string,
	synced_ch_id_buf:         [64]u8,
	synced_ch_name:           string,
	synced_ch_name_buf:       [96]u8,
	synced_ch_topic:          string,
	synced_ch_topic_buf:      [256]u8,
	saving:                   bool,

	// Header notification menu popover state.
	notif_menu_open:          bool,
	notif_pop_content:        [4]dagda.Object_Id,
	notif_pop_items:          [3]dagda.Object_Id,
	notif_pop_hdr_buf:        [96]u8,
	notif_opt_all_buf:        [64]u8,
	notif_opt_mnt_buf:        [64]u8,
	notif_opt_mut_buf:        [64]u8,
	notif_hdr_btn_buf:        [24]u8,

	// Members list (written by worker under app.job_mu, snapshotted on host thread).
	members_ch_id_buf:        [64]u8,
	members_ch_id_len:        int,
	members_loading:          bool,
	members_loaded:           bool,
	members_req_ch_buf:       [64]u8,
	members_req_ch_len:       int,
	members:                  [MAX_CH_DET_MEMBERS_STORED]Channel_Member_Entry,
	member_count:             int,

	// Inline Add Member picker state (host-thread owned).
	add_member_open:          bool,
	add_row_actor_ids:        [MAX_CH_DET_ADD_ROWS][64]u8,
	add_row_actor_lens:       [MAX_CH_DET_ADD_ROWS]int,
	add_row_handles:          [MAX_CH_DET_ADD_ROWS][64]u8,
	add_row_handle_lens:      [MAX_CH_DET_ADD_ROWS]int,
	add_row_labels:           [MAX_CH_DET_ADD_ROWS][128]u8,
	add_row_count:            int,

	// Visible member rows (host-thread owned).
	vis_actor_ids:            [MAX_CH_DET_VISIBLE_ROWS][64]u8,
	vis_actor_lens:           [MAX_CH_DET_VISIBLE_ROWS]int,
	vis_handles:              [MAX_CH_DET_VISIBLE_ROWS][64]u8,
	vis_handle_lens:          [MAX_CH_DET_VISIBLE_ROWS]int,
	vis_name_bufs:            [MAX_CH_DET_VISIBLE_ROWS][96]u8,
	vis_meta_bufs:            [MAX_CH_DET_VISIBLE_ROWS][96]u8,
	vis_count:                int,

	// Per-frame formatted labels.
	mem_hdr_buf:              [48]u8,
	mem_more_buf:             [48]u8,
	dm_title_buf:             [96]u8,
	dm_sub_buf:               [96]u8,
	undo_arch_lbl_buf:        [96]u8,

	// Most recently archived channel (under app.job_mu) for quick Unarchive restore.
	last_archived_id_buf:     [64]u8,
	last_archived_id_len:     int,
	last_archived_name_buf:   [96]u8,
	last_archived_name_len:   int,
}

@(private = "file")
ch_det_active_channel_id :: proc(app: ^Desktop_App) -> string {
	sync.mutex_lock(&app.client_state.mu)
	defer sync.mutex_unlock(&app.client_state.mu)
	if app.client_state.active_channel_id != "" {
		return strings.clone(app.client_state.active_channel_id, context.temp_allocator)
	}
	if len(app.client_state.channels) > 0 {
		return strings.clone(app.client_state.channels[0].id, context.temp_allocator)
	}
	return ""
}

@(private = "file")
ch_det_copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	copy(dst[:n], src[:n])
	return string(dst[:n])
}

@(private = "file")
ch_det_store_buf :: proc(dst: []u8, src: string) -> int {
	n := min(len(src), len(dst))
	copy(dst[:n], src[:n])
	return n
}

@(private = "file")
member_entry_id :: proc(m: ^Channel_Member_Entry) -> string {
	return string(m.id_buf[:m.id_len])
}

@(private = "file")
member_entry_handle :: proc(m: ^Channel_Member_Entry) -> string {
	return string(m.handle_buf[:m.handle_len])
}

@(private = "file")
member_entry_name :: proc(m: ^Channel_Member_Entry) -> string {
	return string(m.name_buf[:m.name_len])
}

@(private = "file")
member_entry_kind :: proc(m: ^Channel_Member_Entry) -> string {
	return string(m.kind_buf[:m.kind_len])
}

@(private = "file")
member_entry_role :: proc(m: ^Channel_Member_Entry) -> string {
	return string(m.role_buf[:m.role_len])
}

normalize_notif_level :: proc(raw: string) -> string {
	if raw == "mentions" {
		return "mentions"
	}
	if raw == "muted" {
		return "muted"
	}
	return "all"
}

notif_level_header_label :: proc(level: string) -> string {
	switch normalize_notif_level(level) {
	case "mentions": return "@ Only"
	case "muted":    return "Muted"
	case:            return "Notifs"
	}
}

notif_level_desc :: proc(level: string) -> string {
	switch normalize_notif_level(level) {
	case "mentions": return "Only @mentions, @here, and @channel"
	case "muted":    return "Silence alerts and unread badge"
	case:            return "Notify on every new message"
	}
}

// Mirrors server RBAC in server/store_pins.odin: only private channels allow member removal,
// permitted for self-leave or workspace/channel owners & admins.
can_remove_channel_member :: proc(
	channel_kind: string,
	target_actor_id: string,
	me: protocol.Actor,
	has_me: bool,
	is_ws_admin: bool,
	my_channel_role: string,
) -> bool {
	if channel_kind != "private" || !has_me || target_actor_id == "" {
		return false
	}
	if me.id == target_actor_id {
		return true
	}
	if is_ws_admin || my_channel_role == "owner" || my_channel_role == "admin" {
		return true
	}
	return false
}

// Collects active workspace actors who are NOT currently in the channel member set.
// Sorted deterministically: online first, humans before agents, alphabetical by display name.
collect_non_member_candidates :: proc(
	actors: []protocol.Actor,
	member_ids: map[string]bool,
	online_ids: map[string]bool,
	allocator := context.temp_allocator,
) -> []protocol.Actor {
	out := make([dynamic]protocol.Actor, 0, len(actors), allocator)
	for a in actors {
		if a.status != "active" || a.id == "" || member_ids[a.id] {
			continue
		}
		append(&out, a)
	}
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

ch_det_clear_state :: proc(app: ^Desktop_App) {
	sync.mutex_lock(&app.job_mu)
	app.ch_det.members_ch_id_len = 0
	app.ch_det.members_req_ch_len = 0
	app.ch_det.members_loading = false
	app.ch_det.members_loaded = false
	app.ch_det.member_count = 0
	app.ch_det.saving = false
	app.ch_det.last_archived_id_len = 0
	app.ch_det.last_archived_name_len = 0
	sync.mutex_unlock(&app.job_mu)
	app.ch_det.notif_menu_open = false
	app.ch_det.add_member_open = false
	app.ch_det.synced_ch_id = ""
	app.ch_det.synced_ch_name = ""
	app.ch_det.synced_ch_topic = ""
}

ch_det_record_archived :: proc(app: ^Desktop_App, ch_id, ch_name: string) {
	sync.mutex_lock(&app.job_mu)
	app.ch_det.last_archived_id_len = ch_det_store_buf(app.ch_det.last_archived_id_buf[:], ch_id)
	app.ch_det.last_archived_name_len = ch_det_store_buf(app.ch_det.last_archived_name_buf[:], ch_name)
	sync.mutex_unlock(&app.job_mu)
}

ch_det_request_members :: proc(app: ^Desktop_App, channel_id: string, force := false) {
	if channel_id == "" {
		return
	}
	should_fetch := false
	sync.mutex_lock(&app.job_mu)
	req_ch := string(app.ch_det.members_req_ch_buf[:app.ch_det.members_req_ch_len])
	loaded_ch := string(app.ch_det.members_ch_id_buf[:app.ch_det.members_ch_id_len])
	if force || (req_ch != channel_id && loaded_ch != channel_id) {
		app.ch_det.members_req_ch_len = ch_det_store_buf(app.ch_det.members_req_ch_buf[:], channel_id)
		app.ch_det.members_loading = true
		if loaded_ch != channel_id {
			app.ch_det.members_loaded = false
			app.ch_det.member_count = 0
			app.ch_det.members_ch_id_len = 0
		}
		should_fetch = true
	}
	sync.mutex_unlock(&app.job_mu)
	if should_fetch {
		enqueue_job(app, {kind = .Load_Channel_Members, str1 = channel_id})
	}
}

sync_channel_details_fields :: proc(app: ^Desktop_App, ch: protocol.Channel, force := false) {
	if force || ch.id != app.ch_det.synced_ch_id || ch.name != app.ch_det.synced_ch_name || ch.topic != app.ch_det.synced_ch_topic {
		if ch.id != app.ch_det.synced_ch_id {
			app.ch_det.add_member_open = false
		}
		app.ch_det.synced_ch_id = ch_det_copy_into(app.ch_det.synced_ch_id_buf[:], ch.id)
		app.ch_det.synced_ch_name = ch_det_copy_into(app.ch_det.synced_ch_name_buf[:], ch.name)
		app.ch_det.synced_ch_topic = ch_det_copy_into(app.ch_det.synced_ch_topic_buf[:], ch.topic)
		app.ch_det.name_text = ch_det_copy_into(app.ch_det.name_buf[:], ch.name)
		app.ch_det.topic_text = ch_det_copy_into(app.ch_det.topic_buf[:], ch.topic)
	}
}

open_channel_details_panel :: proc(app: ^Desktop_App) {
	app.ws_picker_open = false
	app.emoji_picker_open = false
	app.emoji_picker_msg_id = ""
	app.ch_det.notif_menu_open = false
	app.right_panel = .Channel_Details
	app.ch_det.add_member_open = false

	active_ch: protocol.Channel
	has_active := false
	sync.mutex_lock(&app.client_state.mu)
	cid := app.client_state.active_channel_id
	for ch in app.client_state.channels {
		if ch.id == cid {
			active_ch = ch
			has_active = true
			break
		}
	}
	if !has_active && len(app.client_state.channels) > 0 {
		active_ch = app.client_state.channels[0]
		has_active = true
	}
	if has_active {
		active_ch.id = strings.clone(active_ch.id, context.temp_allocator)
		active_ch.name = strings.clone(active_ch.name, context.temp_allocator)
		active_ch.topic = strings.clone(active_ch.topic, context.temp_allocator)
	}
	sync.mutex_unlock(&app.client_state.mu)

	if has_active {
		sync_channel_details_fields(app, active_ch, force = true)
		ch_det_request_members(app, active_ch.id, force = true)
	}
}

toggle_channel_details_panel :: proc(app: ^Desktop_App) {
	if app.right_panel == .Channel_Details {
		app.right_panel = .None
	} else {
		open_channel_details_panel(app)
	}
}

set_channel_notif_level :: proc(app: ^Desktop_App, channel_id, level: string) {
	if channel_id == "" {
		return
	}
	norm := normalize_notif_level(level)
	sync.mutex_lock(&app.client_state.mu)
	if channel_id in app.client_state.notif_level_by_channel {
		app.client_state.notif_level_by_channel[channel_id] = norm
	} else {
		app.client_state.notif_level_by_channel[strings.clone(channel_id)] = norm
	}
	sync.mutex_unlock(&app.client_state.mu)
	enqueue_job(app, {kind = .Set_Notif_Level, str1 = channel_id, str2 = norm})
}

submit_channel_details_save :: proc(app: ^Desktop_App) -> bool {
	active_ch: protocol.Channel
	has_active := false
	sync.mutex_lock(&app.client_state.mu)
	cid := app.client_state.active_channel_id
	for ch in app.client_state.channels {
		if ch.id == cid {
			active_ch = ch
			has_active = true
			break
		}
	}
	if !has_active && len(app.client_state.channels) > 0 {
		active_ch = app.client_state.channels[0]
		has_active = true
	}
	if has_active {
		active_ch.id = strings.clone(active_ch.id, context.temp_allocator)
		active_ch.kind = strings.clone(active_ch.kind, context.temp_allocator)
		active_ch.name = strings.clone(active_ch.name, context.temp_allocator)
		active_ch.topic = strings.clone(active_ch.topic, context.temp_allocator)
	}
	sync.mutex_unlock(&app.client_state.mu)

	if !has_active || active_ch.kind == "dm" || active_ch.kind == "group_dm" {
		return false
	}

	clean_name := sanitize_channel_name_input(app.ch_det.name_text, context.temp_allocator)
	if clean_name == "" {
		set_status_banner(app, "Channel name cannot be empty")
		return true
	}
	clean_topic := strings.trim_space(app.ch_det.topic_text)
	name_changed := clean_name != active_ch.name
	topic_changed := clean_topic != active_ch.topic
	if !name_changed && !topic_changed {
		set_status_banner(app, "No channel changes to save")
		return true
	}

	app.ch_det.name_text = ch_det_copy_into(app.ch_det.name_buf[:], clean_name)
	app.ch_det.topic_text = ch_det_copy_into(app.ch_det.topic_buf[:], clean_topic)
	sync.mutex_lock(&app.job_mu)
	app.ch_det.saving = true
	sync.mutex_unlock(&app.job_mu)
	// flag = true when name changed; num = 1 when topic changed.
	enqueue_job(app, {
		kind = .Update_Channel_Details,
		str1 = active_ch.id,
		str2 = clean_name,
		str3 = clean_topic,
		flag = name_changed,
		num  = topic_changed ? 1 : 0,
	})
	return true
}

// Emits the header `Details` and per-channel `Notifs` buttons to the left of `Pins`.
// Returns the updated left-most button X coordinate so the channel title never overlaps.
build_channel_header_extras :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	bx_in, top_y: f32,
	active_ch: protocol.Channel,
	has_active: bool,
	tip_n: ^int,
) -> f32 {
	t := app.theme
	bx := bx_in

	// 1. Details button (toggles Right_Panel_Mode.Channel_Details).
	det_w: f32 = 60
	bx -= det_w + 6
	det_active := app.right_panel == .Channel_Details
	add_button(app, c, ID_CH_DET_HDR_BTN, "header.details", "Details", {bx, top_y + 14, det_w, 30}, {
		fill          = det_active ? t.bg_active : t.bg_surface,
		hover         = t.bg_hover,
		border        = det_active ? t.accent : t.border,
		text          = t.text_primary,
		corner_radius = 8,
		font_size     = 13,
	})
	if tip_n^ < MAX_TOOLTIPS {
		app.tooltips[tip_n^] = {id = ID_CH_DET_HDR_BTN, text = "Channel Details & Members"}
		tip_n^ += 1
	}

	// 2. Compact per-channel Notification Level button (opens anchored Notification Menu popover).
	level := "all"
	if has_active {
		sync.mutex_lock(&app.client_state.mu)
		level = effective_channel_notif_level(app, app.client_state.notif_level_by_channel[active_ch.id])
		sync.mutex_unlock(&app.client_state.mu)
	}
	notif_lbl := fmt.bprintf(app.ch_det.notif_hdr_btn_buf[:], "%s", notif_level_header_label(level))
	notif_w: f32 = 62
	bx -= notif_w + 6
	notif_fill := app.ch_det.notif_menu_open ? t.bg_active : t.bg_surface
	notif_border := t.border
	notif_txt := t.text_primary
	if app.ch_det.notif_menu_open {
		notif_border = t.accent
	} else if level == "mentions" {
		notif_fill = t.accent_soft
		notif_border = t.accent
		notif_txt = t.accent_hover
	} else if level == "muted" {
		notif_border = t.amber_star
		notif_txt = t.amber_star
	}
	add_button(app, c, ID_CH_DET_NOTIF_BTN, "header.notifications", notif_lbl, {bx, top_y + 14, notif_w, 30}, {
		fill          = notif_fill,
		hover         = t.bg_hover,
		border        = notif_border,
		text          = notif_txt,
		corner_radius = 8,
		font_size     = 12,
	})
	if tip_n^ < MAX_TOOLTIPS {
		tip_txt := fmt.bprintf(app.tooltip_bufs[tip_n^][:], "Notifications: %s", notif_level_desc(level))
		app.tooltips[tip_n^] = {id = ID_CH_DET_NOTIF_BTN, text = tip_txt}
		tip_n^ += 1
	}
	return bx
}

// Emits the anchored per-channel Notification Menu popover (`app.popovers[3]`).
build_channel_notif_popover :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	active_ch: protocol.Channel,
	has_active: bool,
) {
	if !app.ch_det.notif_menu_open || !has_active {
		app.popovers[3] = {}
		return
	}
	t := app.theme
	sync.mutex_lock(&app.client_state.mu)
	level := effective_channel_notif_level(app, app.client_state.notif_level_by_channel[active_ch.id])
	sync.mutex_unlock(&app.client_state.mu)

	is_dm := active_ch.kind == "dm" || active_ch.kind == "group_dm"
	ch_disp := active_ch.name if is_dm else fmt.tprintf("#%s", active_ch.name)
	hdr_s := fmt.bprintf(app.ch_det.notif_pop_hdr_buf[:], "Notifications · %s", truncate_preview(ch_disp, 22))

	pop_w: f32 = 236
	pad: f32 = 8
	hdr_h: f32 = 24
	row_h: f32 = 34

	add_label(app, c, ID_CH_DET_NOTIF_HDR, "notif_menu.header", hdr_s, {pad + 4, pad, pop_w - 2 * pad - 8, hdr_h}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})

	all_lbl := fmt.bprintf(app.ch_det.notif_opt_all_buf[:], "%sAll messages", level == "all" ? "✓  " : "    ")
	mnt_lbl := fmt.bprintf(app.ch_det.notif_opt_mnt_buf[:], "%sMentions only", level == "mentions" ? "✓  " : "    ")
	mut_lbl := fmt.bprintf(app.ch_det.notif_opt_mut_buf[:], "%sMuted", level == "muted" ? "✓  " : "    ")

	py := pad + hdr_h + 2
	add_label(app, c, ID_CH_DET_NOTIF_OPT_ALL, "notif_menu.all", all_lbl, {pad, py, pop_w - 2 * pad, row_h}, {
		box = .None, color = level == "all" ? t.accent_hover : t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 10,
	})
	py += row_h
	add_label(app, c, ID_CH_DET_NOTIF_OPT_MNT, "notif_menu.mentions", mnt_lbl, {pad, py, pop_w - 2 * pad, row_h}, {
		box = .None, color = level == "mentions" ? t.accent_hover : t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 10,
	})
	py += row_h
	add_label(app, c, ID_CH_DET_NOTIF_OPT_MUT, "notif_menu.muted", mut_lbl, {pad, py, pop_w - 2 * pad, row_h}, {
		box = .None, color = level == "muted" ? t.amber_star : t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 10,
	})
	py += row_h

	app.ch_det.notif_pop_content = {
		ID_CH_DET_NOTIF_HDR,
		ID_CH_DET_NOTIF_OPT_ALL,
		ID_CH_DET_NOTIF_OPT_MNT,
		ID_CH_DET_NOTIF_OPT_MUT,
	}
	app.ch_det.notif_pop_items = {
		ID_CH_DET_NOTIF_OPT_ALL,
		ID_CH_DET_NOTIF_OPT_MNT,
		ID_CH_DET_NOTIF_OPT_MUT,
	}
	app.popovers[3] = {
		info      = {id = ID_CH_DET_NOTIF_POP, role = "header.notif_popover"},
		anchor    = .Element,
		anchor_id = ID_CH_DET_NOTIF_BTN,
		side      = .Below,
		size      = {pop_w, py + pad},
		content   = app.ch_det.notif_pop_content[:],
		items     = app.ch_det.notif_pop_items[:],
	}
}

build_channel_details_panel :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w, h: f32) {
	t := app.theme
	pad: f32 = 14
	iw := w - pad * 2
	cpad: f32 = 12
	ciw := iw - cpad * 2
	cur_y := y + HEADER_H + 10

	// Snapshot active channel, workspace role, notif level, actors, and online status.
	active_ch: protocol.Channel
	has_active := false
	me: protocol.Actor
	has_me := false
	cur_ws: protocol.Workspace
	notif_level := "all"

	sync.mutex_lock(&app.client_state.mu)
	me = app.client_state.me
	has_me = app.client_state.has_me
	for ws in app.client_state.workspaces {
		if ws.id == app.client_state.active_workspace_id {
			cur_ws = ws
			break
		}
	}
	cid := app.client_state.active_channel_id
	for ch in app.client_state.channels {
		if ch.id == cid {
			active_ch = ch
			has_active = true
			break
		}
	}
	if !has_active && len(app.client_state.channels) > 0 {
		active_ch = app.client_state.channels[0]
		has_active = true
	}
	if has_active {
		active_ch.id = strings.clone(active_ch.id, context.temp_allocator)
		active_ch.kind = strings.clone(active_ch.kind, context.temp_allocator)
		active_ch.name = strings.clone(active_ch.name, context.temp_allocator)
		active_ch.topic = strings.clone(active_ch.topic, context.temp_allocator)
		notif_level = effective_channel_notif_level(app, app.client_state.notif_level_by_channel[active_ch.id])
	}
	actors_snap := make([dynamic]protocol.Actor, 0, len(app.client_state.actors), context.temp_allocator)
	for a in app.client_state.actors {
		append(&actors_snap, a)
	}
	online_copy := make(map[string]bool, len(app.client_state.online_actor_ids), context.temp_allocator)
	for k, v in app.client_state.online_actor_ids {
		if v {
			online_copy[k] = true
		}
	}
	// #59 Agents: snapshot paused agents and active live status in this channel for the Agents members group.
	paused_copy := make(map[string]bool, len(app.client_state.paused_agent_ids) + 1, context.temp_allocator)
	for k, v in app.client_state.paused_agent_ids {
		if v {
			paused_copy[k] = true
		}
	}
	live_ag_state := make(map[string]string, 8, context.temp_allocator)
	if has_active {
		now_ts := protocol.now_unix()
		if stlist, has_st := app.client_state.agent_statuses_by_channel[active_ch.id]; has_st {
			for ast in stlist {
				if ast.state != "" && ast.state != "idle" && (ast.expires_at == 0 || ast.expires_at > now_ts) && !paused_copy[ast.actor_id] {
					live_ag_state[ast.actor_id] = strings.clone(ast.state, context.temp_allocator)
				}
			}
		}
	}
	sync.mutex_unlock(&app.client_state.mu)

	if !has_active {
		add_label(app, c, ID_CH_DET_MEM_EMPTY_LBL, "ch_det.none", "Select a channel to view its details.", {x + pad, cur_y, iw, 24}, {
			box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		return
	}

	sync_channel_details_fields(app, active_ch)
	ch_det_request_members(app, active_ch.id)

	// Snapshot members & job flags under job_mu.
	members_snap := make([dynamic]Channel_Member_Entry, 0, MAX_CH_DET_MEMBERS_STORED, context.temp_allocator)
	sync.mutex_lock(&app.job_mu)
	saving := app.ch_det.saving
	members_loading := app.ch_det.members_loading
	loaded_ch := string(app.ch_det.members_ch_id_buf[:app.ch_det.members_ch_id_len])
	if loaded_ch == active_ch.id {
		for i in 0 ..< app.ch_det.member_count {
			append(&members_snap, app.ch_det.members[i])
		}
	}
	last_arch_id := strings.clone(string(app.ch_det.last_archived_id_buf[:app.ch_det.last_archived_id_len]), context.temp_allocator)
	last_arch_name := strings.clone(string(app.ch_det.last_archived_name_buf[:app.ch_det.last_archived_name_len]), context.temp_allocator)
	sync.mutex_unlock(&app.job_mu)

	is_dm := active_ch.kind == "dm" || active_ch.kind == "group_dm"
	is_private := active_ch.kind == "private"
	is_ws_admin := is_workspace_admin_for(me, has_me, cur_ws)

	// 1. Rename & Edit Topic Card (for public/private channels) or DM info summary.
	if !is_dm {
		card_h: f32 = 172
		add_rect(app, c, ID_CH_DET_SETTINGS_CARD, "ch_det.settings_card", {x + pad, cur_y, iw, card_h}, t.bg_card, t.border, 1, 9)
		fy := cur_y + 10
		add_label(app, c, ID_CH_DET_NAME_LBL, "ch_det.name_lbl", "Channel Name", {x + pad + cpad, fy, ciw, 16}, {
			box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		fy += 18
		add_el(app, c, {info = {id = ID_CH_DET_NAME_FLD, role = "ch_det.name_input"}, kind = .Label, text = app.ch_det.name_text, bounds = {x + pad + cpad, fy, ciw, 32}})
		fy += 40
		add_label(app, c, ID_CH_DET_TOPIC_LBL, "ch_det.topic_lbl", "Topic", {x + pad + cpad, fy, ciw, 16}, {
			box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		fy += 18
		add_el(app, c, {info = {id = ID_CH_DET_TOPIC_FLD, role = "ch_det.topic_input"}, kind = .Label, text = app.ch_det.topic_text, bounds = {x + pad + cpad, fy, ciw, 32}})
		fy += 42
		add_button(app, c, ID_CH_DET_SAVE_BTN, "ch_det.save_btn", saving ? "Saving…" : "Save Changes", {x + pad + cpad, fy, ciw, 32}, {
			fill          = t.accent,
			hover         = t.accent_hover,
			border        = t.accent,
			text          = {255, 255, 255, 255},
			corner_radius = 7,
			font_size     = 12,
		})
		cur_y += card_h + 10
	} else {
		dm_card_h: f32 = 54
		add_rect(app, c, ID_CH_DET_DM_INFO_CARD, "ch_det.dm_card", {x + pad, cur_y, iw, dm_card_h}, t.bg_card, t.border, 1, 9)
		dm_title := fmt.bprintf(app.ch_det.dm_title_buf[:], "%s", truncate_preview(active_ch.name, 30))
		dm_sub := fmt.bprintf(app.ch_det.dm_sub_buf[:], "%s · %d participants", active_ch.kind == "group_dm" ? "Group DM" : "Direct Message", len(members_snap))
		add_label(app, c, ID_CH_DET_DM_INFO_TITLE, "ch_det.dm_title", dm_title, {x + pad + cpad, cur_y + 8, ciw, 20}, {
			box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
		})
		add_label(app, c, ID_CH_DET_DM_INFO_SUB, "ch_det.dm_sub", dm_sub, {x + pad + cpad, cur_y + 28, ciw, 18}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		cur_y += dm_card_h + 10
	}

	// 2. Notification Level Card (All / Mentions / Muted).
	notif_h: f32 = 86
	add_rect(app, c, ID_CH_DET_NOTIF_CARD, "ch_det.notif_card", {x + pad, cur_y, iw, notif_h}, t.bg_card, t.border, 1, 9)
	add_label(app, c, ID_CH_DET_NOTIF_TITLE, "ch_det.notif_title", "Notifications", {x + pad + cpad, cur_y + 8, ciw, 18}, {
		box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	seg_y := cur_y + 30
	seg_gap: f32 = 6
	seg_w := math.floor((ciw - seg_gap * 2) / 3)
	seg_w3 := ciw - seg_w * 2 - seg_gap * 2

	all_sel := notif_level == "all"
	mnt_sel := notif_level == "mentions"
	mut_sel := notif_level == "muted"

	add_button(app, c, ID_CH_DET_NOTIF_ALL_BTN, "ch_det.notif_all", "All", {x + pad + cpad, seg_y, seg_w, 28}, {
		fill          = all_sel ? t.accent_soft : t.bg_surface,
		hover         = t.bg_hover,
		border        = all_sel ? t.accent : t.border,
		text          = all_sel ? t.text_primary : t.text_secondary,
		corner_radius = 6,
		font_size     = 12,
	})
	add_button(app, c, ID_CH_DET_NOTIF_MNT_BTN, "ch_det.notif_mentions", "Mentions", {x + pad + cpad + seg_w + seg_gap, seg_y, seg_w, 28}, {
		fill          = mnt_sel ? t.accent_soft : t.bg_surface,
		hover         = t.bg_hover,
		border        = mnt_sel ? t.accent : t.border,
		text          = mnt_sel ? t.text_primary : t.text_secondary,
		corner_radius = 6,
		font_size     = 12,
	})
	add_button(app, c, ID_CH_DET_NOTIF_MUT_BTN, "ch_det.notif_muted", "Muted", {x + pad + cpad + (seg_w + seg_gap) * 2, seg_y, seg_w3, 28}, {
		fill          = mut_sel ? t.bg_active : t.bg_surface,
		hover         = t.bg_hover,
		border        = mut_sel ? t.amber_star : t.border,
		text          = mut_sel ? t.amber_star : t.text_secondary,
		corner_radius = 6,
		font_size     = 12,
	})
	add_label(app, c, ID_CH_DET_NOTIF_DESC, "ch_det.notif_desc", notif_level_desc(notif_level), {x + pad + cpad, cur_y + 63, ciw, 16}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cur_y += notif_h + 12

	// Calculate bottom footer reserve for Archive / Unarchive controls.
	show_undo_unarchive := is_ws_admin && last_arch_id != "" && last_arch_id != active_ch.id
	show_archive_footer := is_ws_admin && !is_dm
	footer_h: f32 = 0
	if show_archive_footer {
		footer_h = 56
	}
	if show_undo_unarchive {
		footer_h += 48
	}
	members_bottom := y + h - footer_h - 10

	// 3. Members Section Header + "+ Add Member" toggle.
	mem_hdr := fmt.bprintf(app.ch_det.mem_hdr_buf[:], "MEMBERS (%d)", len(members_snap))
	add_btn_w: f32 = 96
	hdr_lbl_w := (!is_dm ? iw - add_btn_w - 8 : iw)
	add_label(app, c, ID_CH_DET_MEM_HDR, "ch_det.members_hdr", mem_hdr, {x + pad + 2, cur_y + 2, hdr_lbl_w, 20}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	if !is_dm {
		add_toggle_lbl := app.ch_det.add_member_open ? "Done" : "+ Add Member"
		add_button(app, c, ID_CH_DET_ADD_TOGGLE_BTN, "ch_det.add_toggle", add_toggle_lbl, {x + pad + iw - add_btn_w, cur_y, add_btn_w, 24}, {
			fill          = app.ch_det.add_member_open ? t.bg_active : t.bg_surface,
			hover         = t.bg_hover,
			border        = app.ch_det.add_member_open ? t.accent : t.border,
			text          = t.text_primary,
			corner_radius = 6,
			font_size     = 11,
		})
	}
	cur_y += 30

	// Determine current user's channel role and member ID set for filtering non-members.
	my_ch_role := ""
	member_id_set := make(map[string]bool, len(members_snap) + 1, context.temp_allocator)
	for &m in members_snap {
		mid := member_entry_id(&m)
		member_id_set[mid] = true
		if has_me && mid == me.id {
			my_ch_role = member_entry_role(&m)
		}
	}

	// 3a. Inline Add Member Picker (non-member workspace humans & agents with one-click Add).
	app.ch_det.add_row_count = 0
	if app.ch_det.add_member_open && !is_dm {
		cands := collect_non_member_candidates(actors_snap[:], member_id_set, online_copy, context.temp_allocator)
		avail_for_picker := max(members_bottom - cur_y - 60, f32(62))
		max_pick_rows := min(len(cands), min(MAX_CH_DET_ADD_ROWS, max(int((avail_for_picker - 34) / 36), 1)))
		picker_h := f32(34 + max(max_pick_rows, 1) * 36 + 6)
		if len(cands) == 0 {
			picker_h = 62
		}
		if cur_y + picker_h <= members_bottom + 4 {
			add_rect(app, c, ID_CH_DET_ADD_CARD, "ch_det.add_card", {x + pad, cur_y, iw, picker_h}, t.bg_card, t.accent, 1, 9)
			add_label(app, c, ID_CH_DET_ADD_TITLE, "ch_det.add_title", "Add workspace member", {x + pad + cpad, cur_y + 8, ciw, 18}, {
				box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
			})
			py := cur_y + 30
			if len(cands) == 0 {
				add_label(app, c, ID_CH_DET_ADD_EMPTY_LBL, "ch_det.add_empty", "All workspace members are already in this channel.", {x + pad + cpad, py, ciw, 20}, {
					box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
				})
			} else {
				for ci in 0 ..< max_pick_rows {
					cand := cands[ci]
					slot := app.ch_det.add_row_count
					app.ch_det.add_row_actor_lens[slot] = ch_det_store_buf(app.ch_det.add_row_actor_ids[slot][:], cand.id)
					app.ch_det.add_row_handle_lens[slot] = ch_det_store_buf(app.ch_det.add_row_handles[slot][:], cand.handle)
					app.ch_det.add_row_count += 1

					add_rect(app, c, ID_CH_DET_ADD_ROW_BASE + dagda.Object_Id(slot), "ch_det.add_row", {x + pad + 8, py, iw - 16, 32}, t.bg_surface, t.border_subtle, 1, 6)
					dname := cand.display_name if cand.display_name != "" else cand.handle
					tag := " · Agent" if cand.kind == "agent" else ""
					row_raw := fmt.tprintf("%s · @%s%s", dname, cand.handle, tag)
					add_lbl_w := iw - 82
					row_max_chars := max(int(add_lbl_w / 6.4), 20)
					row_lbl := fmt.bprintf(app.ch_det.add_row_labels[slot][:], "%s", truncate_preview(row_raw, row_max_chars))
					add_label(app, c, ID_CH_DET_ADD_NAME_BASE + dagda.Object_Id(slot), "ch_det.add_name", row_lbl, {x + pad + 16, py + 4, add_lbl_w, 24}, {
						box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
					})
					add_button(app, c, ID_CH_DET_ADD_BTN_BASE + dagda.Object_Id(slot), "ch_det.add_btn", "Add", {x + pad + iw - 62, py + 4, 48, 24}, {
						fill          = t.accent,
						hover         = t.accent_hover,
						border        = t.accent,
						text          = {255, 255, 255, 255},
						corner_radius = 6,
						font_size     = 11,
					})
					py += 36
				}
			}
			cur_y += picker_h + 8
		}
	}

	// 3b. Current Members List — grouped into People and Agents (#59 Agents).
	app.ch_det.vis_count = 0
	app.agents.ch_agent_count = 0
	if len(members_snap) == 0 {
		empty_s := "Loading members…" if members_loading else "No members found."
		add_label(app, c, ID_CH_DET_MEM_EMPTY_LBL, "ch_det.members_empty", empty_s, {x + pad + 2, cur_y, iw - 4, 22}, {
			box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
	} else {
		human_indices := make([dynamic]int, 0, len(members_snap), context.temp_allocator)
		agent_indices := make([dynamic]int, 0, len(members_snap), context.temp_allocator)
		for &m, mi in members_snap {
			if member_entry_kind(&m) == "agent" {
				append(&agent_indices, mi)
			} else {
				append(&human_indices, mi)
			}
		}

		row_h: f32 = 44
		rendered := 0

		// People group (show sub-header when channel also has Agents).
		if len(human_indices) > 0 && len(agent_indices) > 0 && cur_y + 18 <= members_bottom {
			phdr := fmt.bprintf(app.agents.ch_people_hdr_buf[:], "PEOPLE (%d)", len(human_indices))
			add_label(app, c, ID_CH_DET_PEOPLE_HDR, "ch_det.people_hdr", phdr, {x + pad + 2, cur_y, iw - 4, 16}, {
				box = .None, color = t.text_muted, font_size = 10, align = .Left, valign = .Middle, inset = 0,
			})
			cur_y += 18
		}

		for mi in human_indices {
			if app.ch_det.vis_count >= MAX_CH_DET_VISIBLE_ROWS || cur_y + row_h > members_bottom {
				break
			}
			m := &members_snap[mi]
			slot := app.ch_det.vis_count
			mid := member_entry_id(m)
			mhandle := member_entry_handle(m)
			mname := member_entry_name(m)
			mrole := member_entry_role(m)

			app.ch_det.vis_actor_lens[slot] = ch_det_store_buf(app.ch_det.vis_actor_ids[slot][:], mid)
			app.ch_det.vis_handle_lens[slot] = ch_det_store_buf(app.ch_det.vis_handles[slot][:], mhandle)
			app.ch_det.vis_count += 1
			rendered += 1

			is_self := has_me && mid == me.id
			can_rem := can_remove_channel_member(active_ch.kind, mid, me, has_me, is_ws_admin, my_ch_role)

			add_rect(app, c, ID_CH_DET_MEM_CARD_BASE + dagda.Object_Id(slot), "ch_det.member_card", {x + pad, cur_y, iw, row_h}, t.bg_card, t.border, 1, 8)

			right_rx := x + pad + iw - 10
			if can_rem {
				rem_w: f32 = 58
				right_rx -= rem_w
				add_button(app, c, ID_CH_DET_MEM_REMOVE_BASE + dagda.Object_Id(slot), "ch_det.member_remove", is_self ? "Leave" : "Remove", {right_rx, cur_y + 10, rem_w, 24}, {
					fill          = t.bg_surface,
					hover         = t.bg_hover,
					border        = t.danger,
					text          = t.danger,
					corner_radius = 6,
					font_size     = 11,
				})
				right_rx -= 8
			}

			text_x := x + pad + 12
			text_w := max(right_rx - text_x, 80)
			max_chars := max(int(text_w / 7), 12)
			disp := mname if mname != "" else mhandle
			name_raw := fmt.tprintf("%s%s", disp, " (you)" if is_self else "")
			name_s := fmt.bprintf(app.ch_det.vis_name_bufs[slot][:], "%s", truncate_preview(name_raw, max_chars))

			role_tag := fmt.tprintf(" · %s", mrole) if (mrole == "owner" || mrole == "admin") else ""
			meta_raw := fmt.tprintf("@%s%s", mhandle, role_tag)
			meta_s := fmt.bprintf(app.ch_det.vis_meta_bufs[slot][:], "%s", truncate_preview(meta_raw, max_chars + 4))
			is_online := online_copy[mid]

			add_label(app, c, ID_CH_DET_MEM_NAME_BASE + dagda.Object_Id(slot), "ch_det.member_name", name_s, {text_x, cur_y + 5, text_w, 18}, {
				box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
			})
			add_label(app, c, ID_CH_DET_MEM_META_BASE + dagda.Object_Id(slot), "ch_det.member_meta", meta_s, {text_x, cur_y + 23, text_w, 16}, {
				box = .None, color = is_online ? t.online_green : t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
			cur_y += row_h + 6
		}

		// Agents group with Paused / Working state and clickable profile inspection.
		if len(agent_indices) > 0 && cur_y + 18 <= members_bottom {
			ahdr := fmt.bprintf(app.agents.ch_agents_hdr_buf[:], "AGENTS (%d)", len(agent_indices))
			add_label(app, c, ID_CH_DET_AGENTS_HDR, "ch_det.agents_hdr", ahdr, {x + pad + 2, cur_y, iw - 4, 16}, {
				box = .None, color = t.accent_hover, font_size = 10, align = .Left, valign = .Middle, inset = 0,
			})
			cur_y += 18
		}
		for mi in agent_indices {
			if app.ch_det.vis_count >= MAX_CH_DET_VISIBLE_ROWS || cur_y + row_h > members_bottom {
				break
			}
			m := &members_snap[mi]
			slot := app.ch_det.vis_count
			mid := member_entry_id(m)
			mhandle := member_entry_handle(m)
			mname := member_entry_name(m)

			app.ch_det.vis_actor_lens[slot] = ch_det_store_buf(app.ch_det.vis_actor_ids[slot][:], mid)
			app.ch_det.vis_handle_lens[slot] = ch_det_store_buf(app.ch_det.vis_handles[slot][:], mhandle)
			app.ch_det.vis_count += 1
			rendered += 1

			ag_slot := app.agents.ch_agent_count
			if ag_slot < MAX_CH_DET_VISIBLE_ROWS {
				app.agents.ch_agent_lens[ag_slot] = ch_det_store_buf(app.agents.ch_agent_ids[ag_slot][:], mid)
				app.agents.ch_agent_count += 1
			}

			can_rem := can_remove_channel_member(active_ch.kind, mid, me, has_me, is_ws_admin, my_ch_role)
			add_rect(app, c, ID_CH_DET_MEM_CARD_BASE + dagda.Object_Id(slot), "ch_det.member_card", {x + pad, cur_y, iw, row_h}, t.bg_card, t.border, 1, 8)

			right_rx := x + pad + iw - 10
			if can_rem {
				rem_w: f32 = 58
				right_rx -= rem_w
				add_button(app, c, ID_CH_DET_MEM_REMOVE_BASE + dagda.Object_Id(slot), "ch_det.member_remove", "Remove", {right_rx, cur_y + 10, rem_w, 24}, {
					fill          = t.bg_surface,
					hover         = t.bg_hover,
					border        = t.danger,
					text          = t.danger,
					corner_radius = 6,
					font_size     = 11,
				})
				right_rx -= 6
			}

			text_x := x + pad + 10
			text_w := max(right_rx - text_x, 80)
			max_chars := max(int(text_w / 7), 12)
			disp := mname if mname != "" else mhandle
			name_raw := fmt.tprintf("%s [AI]", disp)
			name_s := fmt.bprintf(app.ch_det.vis_name_bufs[slot][:], "%s", truncate_preview(name_raw, max_chars))

			is_paused := paused_copy[mid]
			work_state, is_working := live_ag_state[mid]
			state_tag := "Paused" if is_paused else (fmt.tprintf("Working (%s)", work_state) if is_working else "Active")
			state_col := t.amber_star if is_paused else (t.accent_hover if is_working else t.online_green)
			meta_raw := fmt.tprintf("@%s · %s", mhandle, state_tag)
			meta_s := fmt.bprintf(app.ch_det.vis_meta_bufs[slot][:], "%s", truncate_preview(meta_raw, max_chars + 4))

			if ag_slot < MAX_CH_DET_VISIBLE_ROWS {
				add_button(app, c, ID_CH_DET_AGENT_INSPECT_BASE + dagda.Object_Id(ag_slot), "ch_det.agent_inspect", name_s, {text_x, cur_y + 3, text_w, 20}, {
					fill = {0, 0, 0, 0}, hover = t.bg_hover, border = {0, 0, 0, 0}, text = t.text_primary, corner_radius = 5, font_size = 12, align = .Left, inset = 2,
				})
			} else {
				add_label(app, c, ID_CH_DET_MEM_NAME_BASE + dagda.Object_Id(slot), "ch_det.member_name", name_s, {text_x + 2, cur_y + 5, text_w - 2, 18}, {
					box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
				})
			}
			add_label(app, c, ID_CH_DET_MEM_META_BASE + dagda.Object_Id(slot), "ch_det.member_meta", meta_s, {text_x + 2, cur_y + 23, text_w - 2, 16}, {
				box = .None, color = state_col, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
			cur_y += row_h + 6
		}
		if rendered < len(members_snap) && cur_y + 18 <= members_bottom + 4 {
			more_s := fmt.bprintf(app.ch_det.mem_more_buf[:], "+%d more members", len(members_snap) - rendered)
			add_label(app, c, ID_CH_DET_MEM_MORE_LBL, "ch_det.members_more", more_s, {x + pad + 4, cur_y, iw - 8, 18}, {
				box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
		}
	}

	// 4. Footer: Archive / Unarchive Channel (for workspace owners/admins).
	if footer_h > 0 {
		fy := y + h - footer_h
		add_rect(app, c, ID_CH_DET_FOOTER_DIV, "ch_det.footer_div", {x + 1, fy, w - 1, 1}, t.border)
		fy += 8

		if show_undo_unarchive {
			add_rect(app, c, ID_CH_DET_UNARCHIVE_UNDO_CARD, "ch_det.unarchive_card", {x + pad, fy, iw, 38}, t.bg_card, t.border, 1, 8)
			undo_s := fmt.bprintf(app.ch_det.undo_arch_lbl_buf[:], "Archived #%s", truncate_preview(last_arch_name, 18))
			add_label(app, c, ID_CH_DET_UNARCHIVE_UNDO_LBL, "ch_det.unarchive_lbl", undo_s, {x + pad + 10, fy + 8, iw - 102, 22}, {
				box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
			})
			add_button(app, c, ID_CH_DET_UNARCHIVE_UNDO_BTN, "ch_det.unarchive_undo", "Unarchive", {x + pad + iw - 86, fy + 6, 78, 26}, {
				fill          = t.accent,
				hover         = t.accent_hover,
				border        = t.accent,
				text          = {255, 255, 255, 255},
				corner_radius = 6,
				font_size     = 11,
			})
			fy += 46
		}

		if show_archive_footer {
			if active_ch.archived_at > 0 {
				add_button(app, c, ID_CH_DET_ARCHIVE_BTN, "ch_det.unarchive_btn", "Unarchive Channel", {x + pad, fy, iw, 34}, {
					fill          = t.accent,
					hover         = t.accent_hover,
					border        = t.accent,
					text          = {255, 255, 255, 255},
					corner_radius = 7,
					font_size     = 12,
				})
			} else if active_ch.name != "general" {
				add_button(app, c, ID_CH_DET_ARCHIVE_BTN, "ch_det.archive_btn", "Archive Channel", {x + pad, fy, iw, 34}, {
					fill          = t.bg_surface,
					hover         = t.bg_hover,
					border        = t.danger,
					text          = t.danger,
					corner_radius = 7,
					font_size     = 12,
				})
			} else {
				add_label(app, c, ID_CH_DET_ARCHIVE_HINT, "ch_det.archive_hint", "#general is the default channel and cannot be archived.", {x + pad, fy + 6, iw, 20}, {
					box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
				})
			}
		}
	}
}

handle_channel_details_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	switch id {
	case ID_CH_DET_HDR_BTN, ID_CH_TITLE:
		toggle_channel_details_panel(app)
		return true

	case ID_CH_DET_NOTIF_BTN:
		app.ch_det.notif_menu_open = !app.ch_det.notif_menu_open
		if app.ch_det.notif_menu_open {
			app.ws_picker_open = false
			app.emoji_picker_open = false
			app.emoji_picker_msg_id = ""
		}
		return true

	case ID_CH_DET_SAVE_BTN:
		return submit_channel_details_save(app)

	case ID_CH_DET_NOTIF_ALL_BTN:
		if cid := ch_det_active_channel_id(app); cid != "" {
			set_channel_notif_level(app, cid, "all")
		}
		return true

	case ID_CH_DET_NOTIF_MNT_BTN:
		if cid := ch_det_active_channel_id(app); cid != "" {
			set_channel_notif_level(app, cid, "mentions")
		}
		return true

	case ID_CH_DET_NOTIF_MUT_BTN:
		if cid := ch_det_active_channel_id(app); cid != "" {
			set_channel_notif_level(app, cid, "muted")
		}
		return true

	case ID_CH_DET_ADD_TOGGLE_BTN:
		app.ch_det.add_member_open = !app.ch_det.add_member_open
		return true

	case ID_CH_DET_ARCHIVE_BTN:
		active_ch: protocol.Channel
		has_active := false
		sync.mutex_lock(&app.client_state.mu)
		cid := app.client_state.active_channel_id
		for ch in app.client_state.channels {
			if ch.id == cid {
				active_ch = ch
				has_active = true
				break
			}
		}
		if has_active {
			active_ch.id = strings.clone(active_ch.id, context.temp_allocator)
			active_ch.name = strings.clone(active_ch.name, context.temp_allocator)
		}
		sync.mutex_unlock(&app.client_state.mu)
		if !has_active || active_ch.id == "" {
			return false
		}
		if active_ch.archived_at > 0 {
			enqueue_job(app, {kind = .Unarchive_Channel, str1 = active_ch.id})
		} else {
			enqueue_job(app, {kind = .Archive_Channel, str1 = active_ch.id})
		}
		return true

	case ID_CH_DET_UNARCHIVE_UNDO_BTN:
		sync.mutex_lock(&app.job_mu)
		arch_id := strings.clone(string(app.ch_det.last_archived_id_buf[:app.ch_det.last_archived_id_len]), context.temp_allocator)
		sync.mutex_unlock(&app.job_mu)
		if arch_id != "" {
			enqueue_job(app, {kind = .Unarchive_Channel, str1 = arch_id})
			return true
		}
		return false
	}

	// Dynamic member Remove / Leave buttons.
	if id >= ID_CH_DET_MEM_REMOVE_BASE && id < ID_CH_DET_MEM_REMOVE_BASE + dagda.Object_Id(app.ch_det.vis_count) {
		slot := int(id - ID_CH_DET_MEM_REMOVE_BASE)
		aid := string(app.ch_det.vis_actor_ids[slot][:app.ch_det.vis_actor_lens[slot]])
		hdl := string(app.ch_det.vis_handles[slot][:app.ch_det.vis_handle_lens[slot]])
		cid := ch_det_active_channel_id(app)
		if cid != "" && aid != "" {
			enqueue_job(app, {kind = .Remove_Channel_Member, str1 = cid, str2 = aid, str3 = hdl})
			return true
		}
	}

	// Dynamic Add Member one-click buttons.
	if id >= ID_CH_DET_ADD_BTN_BASE && id < ID_CH_DET_ADD_BTN_BASE + dagda.Object_Id(app.ch_det.add_row_count) {
		slot := int(id - ID_CH_DET_ADD_BTN_BASE)
		aid := string(app.ch_det.add_row_actor_ids[slot][:app.ch_det.add_row_actor_lens[slot]])
		hdl := string(app.ch_det.add_row_handles[slot][:app.ch_det.add_row_handle_lens[slot]])
		cid := ch_det_active_channel_id(app)
		if cid != "" && aid != "" {
			enqueue_job(app, {kind = .Add_Channel_Member, str1 = cid, str2 = aid, str3 = hdl})
			return true
		}
	}

	return false
}

handle_channel_notif_popover :: proc(app: ^Desktop_App, ev: sdlhost.Popover_Event) -> bool {
	if ev.popover_id != ID_CH_DET_NOTIF_POP {
		return false
	}
	switch ev.kind {
	case .Highlight:
		return false
	case .Dismiss:
		app.ch_det.notif_menu_open = false
		return true
	case .Accept:
		app.ch_det.notif_menu_open = false
		cid := ch_det_active_channel_id(app)
		if cid == "" {
			return true
		}
		switch ev.item_id {
		case ID_CH_DET_NOTIF_OPT_ALL: set_channel_notif_level(app, cid, "all")
		case ID_CH_DET_NOTIF_OPT_MNT: set_channel_notif_level(app, cid, "mentions")
		case ID_CH_DET_NOTIF_OPT_MUT: set_channel_notif_level(app, cid, "muted")
		}
		return true
	}
	return false
}

handle_channel_details_text_before_commit :: proc(
	app: ^Desktop_App,
	prop: sdlhost.Text_Edit_Proposal,
) -> (sdlhost.Text_Edit_Decision, bool) {
	if prop.field_id == ID_CH_DET_NAME_FLD && prop.source == .Return {
		app.ch_det.name_text = ch_det_copy_into(app.ch_det.name_buf[:], prop.current_text)
		_ = submit_channel_details_save(app)
		return {kind = .Refuse}, true
	}
	if prop.field_id == ID_CH_DET_TOPIC_FLD && prop.source == .Return {
		app.ch_det.topic_text = ch_det_copy_into(app.ch_det.topic_buf[:], prop.current_text)
		_ = submit_channel_details_save(app)
		return {kind = .Refuse}, true
	}
	return {}, false
}

handle_channel_details_text_commit :: proc(app: ^Desktop_App, id: dagda.Object_Id, new_text: string) -> bool {
	switch id {
	case ID_CH_DET_NAME_FLD:
		app.ch_det.name_text = ch_det_copy_into(app.ch_det.name_buf[:], new_text)
		return true
	case ID_CH_DET_TOPIC_FLD:
		app.ch_det.topic_text = ch_det_copy_into(app.ch_det.topic_buf[:], new_text)
		return true
	}
	return false
}

// Worker thread handlers for Channel Details jobs.
worker_update_channel_details :: proc(app: ^Desktop_App, job: ^Net_Job) {
	name_arg: Maybe(string) = job.str2 if job.flag else nil
	topic_arg: Maybe(string) = job.str3 if job.num != 0 else nil
	ch, err := client.api_update_channel(&app.api, job.str1, name = name_arg, topic = topic_arg)
	sync.mutex_lock(&app.job_mu)
	app.ch_det.saving = false
	sync.mutex_unlock(&app.job_mu)
	if err != "" {
		set_status_banner(app, "Channel update failed: %s", err)
	} else {
		sync.mutex_lock(&app.client_state.mu)
		for &existing in app.client_state.channels {
			if existing.id == ch.id {
				existing.name = ch.name
				existing.topic = ch.topic
				break
			}
		}
		sync.mutex_unlock(&app.client_state.mu)
		set_status_banner(app, "Saved changes to #%s", ch.name)
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

ch_det_worker_unarchive_channel :: proc(app: ^Desktop_App, ch_id: string) {
	ch, err := client.api_update_channel(&app.api, ch_id, archived = false)
	if err != "" {
		set_status_banner(app, "Unarchive failed: %s", err)
	} else {
		sync.mutex_lock(&app.client_state.mu)
		found := false
		for &existing in app.client_state.channels {
			if existing.id == ch.id {
				existing.archived_at = 0
				existing.name = ch.name
				existing.topic = ch.topic
				found = true
				break
			}
		}
		if !found {
			append(&app.client_state.channels, ch)
		}
		sync.mutex_unlock(&app.client_state.mu)
		sync.mutex_lock(&app.job_mu)
		if string(app.ch_det.last_archived_id_buf[:app.ch_det.last_archived_id_len]) == ch.id {
			app.ch_det.last_archived_id_len = 0
			app.ch_det.last_archived_name_len = 0
		}
		sync.mutex_unlock(&app.job_mu)
		if sync.atomic_load(&app.ws_started) {
			client.ws_client_subscribe(&app.ws, {ch.id})
		}
		_ = client.state_select_channel(&app.client_state, &app.api, ch.id)
		set_status_banner(app, "Unarchived #%s", ch.name)
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_load_channel_members :: proc(app: ^Desktop_App, ch_id: string) {
	if ch_id == "" {
		return
	}
	members, err := client.api_list_channel_members(&app.api, ch_id, context.temp_allocator)
	sync.mutex_lock(&app.job_mu)
	app.ch_det.members_loading = false
	if err == "" {
		app.ch_det.members_ch_id_len = ch_det_store_buf(app.ch_det.members_ch_id_buf[:], ch_id)
		app.ch_det.members_loaded = true
		n := min(len(members), MAX_CH_DET_MEMBERS_STORED)
		app.ch_det.member_count = n
		for i in 0 ..< n {
			m := members[i]
			e := &app.ch_det.members[i]
			e.id_len = ch_det_store_buf(e.id_buf[:], m.actor.id)
			e.handle_len = ch_det_store_buf(e.handle_buf[:], m.actor.handle)
			e.name_len = ch_det_store_buf(e.name_buf[:], m.actor.display_name)
			e.kind_len = ch_det_store_buf(e.kind_buf[:], m.actor.kind)
			e.role_len = ch_det_store_buf(e.role_buf[:], m.role)
		}
	}
	sync.mutex_unlock(&app.job_mu)
	if err != "" {
		set_status_banner(app, "Failed to load members: %s", err)
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_add_channel_member :: proc(app: ^Desktop_App, ch_id, actor_id, handle: string) {
	err := client.api_add_channel_member(&app.api, ch_id, actor_id)
	if err != "" {
		set_status_banner(app, "Add member failed: %s", err)
		_ = sdlhost.request_rebuild(app.rebuild_handle)
		return
	}
	worker_load_channel_members(app, ch_id)
	if handle != "" {
		set_status_banner(app, "Added @%s to channel", handle)
	} else {
		set_status_banner(app, "Member added to channel")
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_remove_channel_member :: proc(app: ^Desktop_App, ch_id, actor_id, handle: string) {
	err := client.api_remove_channel_member(&app.api, ch_id, actor_id)
	if err != "" {
		set_status_banner(app, "Remove member failed: %s", err)
		_ = sdlhost.request_rebuild(app.rebuild_handle)
		return
	}
	is_self := false
	fallback_id := ""
	sync.mutex_lock(&app.client_state.mu)
	is_self = app.client_state.has_me && app.client_state.me.id == actor_id
	if is_self {
		for existing, idx in app.client_state.channels {
			if existing.id == ch_id {
				ordered_remove(&app.client_state.channels, idx)
				break
			}
		}
		if app.client_state.active_channel_id == ch_id {
			for rem in app.client_state.channels {
				if fallback_id == "" || rem.name == "general" {
					fallback_id = strings.clone(rem.id, context.temp_allocator)
				}
			}
			if fallback_id == "" {
				app.client_state.active_channel_id = ""
			}
		}
	}
	sync.mutex_unlock(&app.client_state.mu)

	if is_self {
		if fallback_id != "" {
			_ = client.state_select_channel(&app.client_state, &app.api, fallback_id)
			worker_load_channel_members(app, fallback_id)
		}
		set_status_banner(app, "Left channel")
	} else {
		worker_load_channel_members(app, ch_id)
		if handle != "" {
			set_status_banner(app, "Removed @%s from channel", handle)
		} else {
			set_status_banner(app, "Member removed from channel")
		}
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}
