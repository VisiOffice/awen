package main

import "core:encoding/base64"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

// #36 Admin Tabs (Archived Channels & Audit Log) + Custom Workspace Emoji.
// All Object_Ids strictly reside inside the reserved range 3_800 .. 3_999.

MAX_ADMIN_ARCHIVED      :: 10
MAX_ADMIN_AUDIT         :: 12
MAX_ADMIN_EMOJI         :: 8
MAX_PICKER_CUSTOM_EMOJI :: 6

CEMOJI_MAX_DATA_URL_BYTES :: 128 * 1024
CEMOJI_MAX_UPLOAD_BYTES   :: 2 * 1024 * 1024

// Admin segmented tab IDs (3_800 .. 3_809).
ID_ADMIN_TAB_ARCHIVED :: dagda.Object_Id(3_800)
ID_ADMIN_TAB_AUDIT    :: dagda.Object_Id(3_801)
ID_ADMIN_TAB_EMOJI    :: dagda.Object_Id(3_802)

// Archived Channels tab IDs (3_810 .. 3_859).
ID_ARCH_HDR          :: dagda.Object_Id(3_810)
ID_ARCH_REFRESH      :: dagda.Object_Id(3_811)
ID_ARCH_SUB          :: dagda.Object_Id(3_812)
ID_ARCH_EMPTY        :: dagda.Object_Id(3_813)
ID_ARCH_CARD_BASE    :: dagda.Object_Id(3_820) // 3_820 .. 3_829
ID_ARCH_NAME_BASE    :: dagda.Object_Id(3_830) // 3_830 .. 3_839
ID_ARCH_META_BASE    :: dagda.Object_Id(3_840) // 3_840 .. 3_849
ID_ARCH_RESTORE_BASE :: dagda.Object_Id(3_850) // 3_850 .. 3_859

// Audit Log tab IDs (3_870 .. 3_927).
ID_AUDIT_HDR         :: dagda.Object_Id(3_870)
ID_AUDIT_REFRESH     :: dagda.Object_Id(3_871)
ID_AUDIT_SUB         :: dagda.Object_Id(3_872)
ID_AUDIT_EMPTY       :: dagda.Object_Id(3_873)
ID_AUDIT_FORB_CARD   :: dagda.Object_Id(3_874)
ID_AUDIT_CARD_BASE   :: dagda.Object_Id(3_880) // 3_880 .. 3_891
ID_AUDIT_ACTION_BASE :: dagda.Object_Id(3_892) // 3_892 .. 3_903
ID_AUDIT_DETAIL_BASE :: dagda.Object_Id(3_904) // 3_904 .. 3_915
ID_AUDIT_TIME_BASE   :: dagda.Object_Id(3_916) // 3_916 .. 3_927

// Custom Workspace Emoji tab IDs (3_930 .. 3_979).
ID_CEMOJI_FORM_CARD  :: dagda.Object_Id(3_930)
ID_CEMOJI_FORM_TITLE :: dagda.Object_Id(3_931)
ID_CEMOJI_SLUG_LBL   :: dagda.Object_Id(3_932)
ID_CEMOJI_SLUG_FLD   :: dagda.Object_Id(3_933)
ID_CEMOJI_PICK_BTN   :: dagda.Object_Id(3_934)
ID_CEMOJI_FILE_LBL   :: dagda.Object_Id(3_935)
ID_CEMOJI_UPLOAD_BTN :: dagda.Object_Id(3_936)
ID_CEMOJI_LIST_HDR   :: dagda.Object_Id(3_937)
ID_CEMOJI_EMPTY_LBL  :: dagda.Object_Id(3_938)
ID_CEMOJI_CARD_BASE  :: dagda.Object_Id(3_940) // 3_940 .. 3_947
ID_CEMOJI_THUMB_BASE :: dagda.Object_Id(3_948) // 3_948 .. 3_955
ID_CEMOJI_CODE_BASE  :: dagda.Object_Id(3_956) // 3_956 .. 3_963
ID_CEMOJI_META_BASE  :: dagda.Object_Id(3_964) // 3_964 .. 3_971
ID_CEMOJI_DEL_BASE   :: dagda.Object_Id(3_972) // 3_972 .. 3_979

// Reaction Picker custom emoji section IDs (3_988 .. 3_995).
ID_CEMOJI_RX_HDR     :: dagda.Object_Id(3_988)
ID_CEMOJI_RX_BASE    :: dagda.Object_Id(3_990) // 3_990 .. 3_995

Audit_Tone :: enum {
	Neutral,
	Ok,
	Warn,
	Danger,
}

Admin_Ext_State :: struct {
	mu:                    sync.Mutex,

	// Archived channels state
	archived_channels:     [dynamic]protocol.Channel,
	archived_loading:      bool,
	archived_loaded:       bool,
	archived_hdr_buf:      [48]u8,
	archived_row_id_bufs:  [MAX_ADMIN_ARCHIVED][64]u8,
	archived_row_id_lens:  [MAX_ADMIN_ARCHIVED]int,
	archived_row_ch_bufs:  [MAX_ADMIN_ARCHIVED][64]u8,
	archived_row_ch_lens:  [MAX_ADMIN_ARCHIVED]int,
	archived_row_name_bufs:[MAX_ADMIN_ARCHIVED][96]u8,
	archived_row_meta_bufs:[MAX_ADMIN_ARCHIVED][128]u8,
	archived_row_count:    int,

	// Audit log state
	audit_logs:            [dynamic]protocol.Audit_Log_Entry,
	audit_loading:         bool,
	audit_loaded:          bool,
	audit_forbidden:       bool,
	audit_hdr_buf:         [48]u8,
	audit_action_bufs:     [MAX_ADMIN_AUDIT][96]u8,
	audit_detail_bufs:     [MAX_ADMIN_AUDIT][140]u8,
	audit_time_bufs:       [MAX_ADMIN_AUDIT][32]u8,

	// Custom emoji upload form & list state
	emoji_slug_text:       string,
	emoji_slug_buf:        [48]u8,
	emoji_file_path:       string,
	emoji_file_path_buf:   [512]u8,
	emoji_file_name:       string,
	emoji_file_name_buf:   [96]u8,
	emoji_uploading:       bool,
	emoji_clear_form:      bool,
	emoji_list_hdr_buf:    [48]u8,
	emoji_file_lbl_buf:    [96]u8,
	emoji_row_slug_bufs:   [MAX_ADMIN_EMOJI][48]u8,
	emoji_row_slug_lens:   [MAX_ADMIN_EMOJI]int,
	emoji_row_code_bufs:   [MAX_ADMIN_EMOJI][52]u8,
	emoji_row_meta_bufs:   [MAX_ADMIN_EMOJI][96]u8,
	emoji_row_count:       int,

	// Reaction picker custom emoji section state
	rx_custom_slugs:       [MAX_PICKER_CUSTOM_EMOJI][40]u8,
	rx_custom_lens:        [MAX_PICKER_CUSTOM_EMOJI]int,
	rx_custom_labels:      [MAX_PICKER_CUSTOM_EMOJI][48]u8,
	rx_custom_count:       int,
}

@(private = "file")
CEMOJI_FILE_FILTERS := [?]sdlhost.File_Dialog_Filter{
	{name = "Emoji Images", pattern = "png;gif;webp;jpg;jpeg"},
}

@(private = "file")
ext_copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	copy(dst[:n], src[:n])
	return string(dst[:n])
}

@(private = "file")
clone_channel :: proc(ch: protocol.Channel) -> protocol.Channel {
	out := ch
	out.id = strings.clone(ch.id)
	out.workspace_id = strings.clone(ch.workspace_id)
	out.kind = strings.clone(ch.kind)
	out.name = strings.clone(ch.name)
	out.topic = strings.clone(ch.topic)
	return out
}

@(private = "file")
free_channel :: proc(ch: ^protocol.Channel) {
	delete(ch.id)
	delete(ch.workspace_id)
	delete(ch.kind)
	delete(ch.name)
	delete(ch.topic)
	ch^ = {}
}

@(private = "file")
clone_audit_entry :: proc(e: protocol.Audit_Log_Entry) -> protocol.Audit_Log_Entry {
	out := e
	out.id = strings.clone(e.id)
	out.workspace_id = strings.clone(e.workspace_id)
	out.actor_id = strings.clone(e.actor_id)
	out.action = strings.clone(e.action)
	out.target_id = strings.clone(e.target_id)
	out.detail = strings.clone(e.detail)
	return out
}

@(private = "file")
free_audit_entry :: proc(e: ^protocol.Audit_Log_Entry) {
	delete(e.id)
	delete(e.workspace_id)
	delete(e.actor_id)
	delete(e.action)
	delete(e.target_id)
	delete(e.detail)
	e^ = {}
}

@(private = "file")
clear_archived_locked :: proc(ext: ^Admin_Ext_State) {
	for &ch in ext.archived_channels {
		free_channel(&ch)
	}
	clear(&ext.archived_channels)
}

@(private = "file")
clear_audit_locked :: proc(ext: ^Admin_Ext_State) {
	for &e in ext.audit_logs {
		free_audit_entry(&e)
	}
	clear(&ext.audit_logs)
}

admin_ext_init :: proc(app: ^Desktop_App) {
	app.admin_ext.archived_channels = make([dynamic]protocol.Channel)
	app.admin_ext.audit_logs = make([dynamic]protocol.Audit_Log_Entry)
}

admin_ext_reset_for_workspace :: proc(app: ^Desktop_App) {
	sync.mutex_lock(&app.admin_ext.mu)
	clear_archived_locked(&app.admin_ext)
	clear_audit_locked(&app.admin_ext)
	app.admin_ext.archived_loading = false
	app.admin_ext.archived_loaded = false
	app.admin_ext.audit_loading = false
	app.admin_ext.audit_loaded = false
	app.admin_ext.audit_forbidden = false
	app.admin_ext.emoji_uploading = false
	app.admin_ext.emoji_clear_form = false
	sync.mutex_unlock(&app.admin_ext.mu)

	app.admin_ext.emoji_slug_text = ext_copy_into(app.admin_ext.emoji_slug_buf[:], "")
	app.admin_ext.emoji_file_path = ext_copy_into(app.admin_ext.emoji_file_path_buf[:], "")
	app.admin_ext.emoji_file_name = ext_copy_into(app.admin_ext.emoji_file_name_buf[:], "")
}

admin_ext_destroy :: proc(app: ^Desktop_App) {
	sync.mutex_lock(&app.admin_ext.mu)
	clear_archived_locked(&app.admin_ext)
	clear_audit_locked(&app.admin_ext)
	delete(app.admin_ext.archived_channels)
	delete(app.admin_ext.audit_logs)
	sync.mutex_unlock(&app.admin_ext.mu)
}

// Normalizes user-entered emoji shortcode (matching server/store_emoji.odin & CustomEmojiModal.tsx).
normalize_emoji_shortcode :: proc(raw: string, allocator := context.temp_allocator) -> (slug: string, ok: bool) {
	trimmed := strings.trim_space(raw)
	trimmed = strings.trim(trimmed, ":")
	if len(trimmed) < 2 || len(trimmed) > 32 {
		return "", false
	}
	lowered := strings.to_lower(trimmed, allocator)
	for i := 0; i < len(lowered); i += 1 {
		c := lowered[i]
		valid := (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !valid {
			return "", false
		}
	}
	return lowered, true
}

// Suggests a clean [a-z0-9_-] shortcode from an uploaded filename (matching CustomEmojiModal.tsx).
suggest_emoji_shortcode_from_filename :: proc(filename: string, allocator := context.temp_allocator) -> string {
	base := filepath.base(filename)
	if dot := strings.last_index_byte(base, '.'); dot > 0 {
		base = base[:dot]
	}
	b := strings.builder_make(0, min(len(base), 32), allocator)
	prev_sep := false
	for i := 0; i < len(base) && strings.builder_len(b) < 32; i += 1 {
		ch := base[i]
		if ch >= 'A' && ch <= 'Z' {
			ch = ch + ('a' - 'A')
		}
		if (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-' {
			strings.write_byte(&b, ch)
			prev_sep = false
		} else {
			if !prev_sep && strings.builder_len(b) > 0 {
				strings.write_byte(&b, '_')
				prev_sep = true
			}
		}
	}
	out := strings.trim(strings.to_string(b), "_-")
	if len(out) > 32 {
		out = out[:32]
	}
	return out
}

// Maps server audit action strings to human-friendly labels & tones (matching AdminModal.tsx).
audit_action_meta :: proc(action: string) -> (label: string, tone: Audit_Tone) {
	switch action {
	case "agent.created":            return "Agent Spawned", .Ok
	case "actor.revoked":            return "Actor Revoked", .Danger
	case "message.moderated_delete": return "Message Moderated", .Danger
	case "channel.archived":         return "Channel Archived", .Warn
	case "channel.unarchived":       return "Channel Restored", .Ok
	case "workspace.updated":        return "Workspace Renamed", .Neutral
	}
	return action != "" ? action : "Event", .Neutral
}

// Formats a unix timestamp cleanly as relative time ("just now", "5m ago", "2h ago") or "HH:MM" / "Mon DD".
format_relative_or_hhmm :: proc(buf: []u8, ts, now_ts: i64) -> string {
	if ts <= 0 {
		return ""
	}
	diff := now_ts - ts
	if diff >= 0 && diff < 60 {
		return fmt.bprintf(buf, "just now")
	}
	if diff >= 60 && diff < 3600 {
		return fmt.bprintf(buf, "%dm ago", diff / 60)
	}
	if diff >= 3600 && diff < 86400 {
		t := time.unix(ts, 0)
		h, m, _ := time.clock_from_time(t)
		return fmt.bprintf(buf, "%02d:%02d", h, m)
	}
	MONTHS := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
	_, mon, day := time.date(time.unix(ts, 0))
	m_idx := int(mon) - 1
	m_str := MONTHS[m_idx] if (m_idx >= 0 && m_idx < 12) else ""
	return fmt.bprintf(buf, "%s %d", m_str, day)
}

// Detects raster image format & MIME from magic bytes (fallback to filename extension).
cemoji_detect_image :: proc(data: []u8, filename: string) -> (mime: string, img_fmt: Image_Source_Format, ok: bool) {
	if len(data) >= 8 &&
	   data[0] == 0x89 && data[1] == 'P' && data[2] == 'N' && data[3] == 'G' &&
	   data[4] == 0x0D && data[5] == 0x0A && data[6] == 0x1A && data[7] == 0x0A {
		return "image/png", .PNG, true
	}
	if len(data) >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF {
		return "image/jpeg", .JPEG, true
	}
	if len(data) >= 6 &&
	   data[0] == 'G' && data[1] == 'I' && data[2] == 'F' && data[3] == '8' &&
	   (data[4] == '7' || data[4] == '9') && data[5] == 'a' {
		return "image/gif", .GIF, true
	}
	if len(data) >= 12 &&
	   data[0] == 'R' && data[1] == 'I' && data[2] == 'F' && data[3] == 'F' &&
	   data[8] == 'W' && data[9] == 'E' && data[10] == 'B' && data[11] == 'P' {
		return "image/webp", .WebP, true
	}
	ext := strings.to_lower(filepath.ext(filename), context.temp_allocator)
	switch ext {
	case ".png":          return "image/png", .PNG, true
	case ".jpg", ".jpeg": return "image/jpeg", .JPEG, true
	case ".gif":          return "image/gif", .GIF, true
	case ".webp":         return "image/webp", .WebP, true
	}
	return "", .PNG, false
}

// Decodes a `data:image/(png|gif|webp|jpeg|jpg);base64,...` URI into raw image bytes.
decode_data_url_image :: proc(
	url: string,
	allocator := context.allocator,
) -> (
	bytes: []u8,
	img_fmt: Image_Source_Format,
	ok: bool,
) {
	if !strings.has_prefix(url, "data:image/") {
		return nil, .PNG, false
	}
	comma := strings.index_byte(url, ',')
	if comma <= 0 || comma + 1 >= len(url) {
		return nil, .PNG, false
	}
	header := strings.to_lower(url[:comma], context.temp_allocator)
	if !strings.contains(header, ";base64") || strings.contains(header, "svg") {
		return nil, .PNG, false
	}
	b64_payload := url[comma + 1:]
	decoded, derr := base64.decode(b64_payload, allocator = allocator)
	if derr != nil || len(decoded) == 0 {
		delete(decoded, allocator)
		return nil, .PNG, false
	}
	_, detected_fmt, fmt_ok := cemoji_detect_image(decoded, "")
	if !fmt_ok {
		switch {
		case strings.contains(header, "image/png"):  detected_fmt = .PNG; fmt_ok = true
		case strings.contains(header, "image/gif"):  detected_fmt = .GIF; fmt_ok = true
		case strings.contains(header, "image/webp"): detected_fmt = .WebP; fmt_ok = true
		case strings.contains(header, "image/jpeg"), strings.contains(header, "image/jpg"):
			detected_fmt = .JPEG; fmt_ok = true
		}
	}
	if !fmt_ok {
		delete(decoded, allocator)
		return nil, .PNG, false
	}
	return decoded, detected_fmt, true
}

// Encodes raw image bytes into a `data:<mime>;base64,...` URI.
encode_image_data_url :: proc(data: []u8, mime: string, allocator := context.temp_allocator) -> string {
	encoded := base64.encode(data, allocator = context.temp_allocator)
	return fmt.aprintf("data:%s;base64,%s", mime, encoded, allocator = allocator)
}

// Returns true if `slug` (without colons) is a registered custom emoji in the active workspace.
cemoji_exists :: proc(app: ^Desktop_App, slug: string) -> bool {
	if len(slug) < 2 || len(slug) > 32 {
		return false
	}
	low := strings.to_lower(slug, context.temp_allocator)
	sync.mutex_lock(&app.client_state.mu)
	_, ok := app.client_state.custom_emoji[low]
	sync.mutex_unlock(&app.client_state.mu)
	return ok
}

// Snapshots and alphabetically sorts workspace custom emoji for UI display & autocomplete.
cemoji_collect_sorted :: proc(app: ^Desktop_App, allocator := context.temp_allocator) -> []protocol.Custom_Emoji {
	sync.mutex_lock(&app.client_state.mu)
	out := make([dynamic]protocol.Custom_Emoji, 0, len(app.client_state.custom_emoji), allocator)
	for _, ce in app.client_state.custom_emoji {
		if ce.shortcode != "" {
			append(&out, ce)
		}
	}
	sync.mutex_unlock(&app.client_state.mu)
	slice.sort_by(out[:], proc(a, b: protocol.Custom_Emoji) -> bool {
		return a.shortcode < b.shortcode
	})
	return out[:]
}

// Looks up or decodes/fetches a custom emoji thumbnail in the shared Dagda image cache.
cemoji_cache_get_or_request :: proc(app: ^Desktop_App, ce: protocol.Custom_Emoji) -> (state: Image_Fetch_State, dagda_id: u64) {
	if ce.image_url == "" {
		return .Failed, 0
	}
	cache_key := fmt.tprintf("cemoji:%s:%s", ce.id != "" ? ce.id : ce.shortcode, ce.shortcode)

	sync.mutex_lock(&app.att_mu)
	app.image_lru_clock += 1
	tick := app.image_lru_clock

	for &slot in app.image_cache {
		if slot.state != .Empty && slot.att_id == cache_key {
			slot.last_used = tick
			st := slot.state
			did := slot.dagda_id
			sync.mutex_unlock(&app.att_mu)
			return st, did
		}
	}

	// Pick empty slot or evict least-recently-used slot.
	chosen := -1
	for i in 0 ..< MAX_CACHED_IMAGES {
		if app.image_cache[i].state == .Empty {
			chosen = i
			break
		}
	}
	if chosen < 0 {
		best_tick := max(u64)
		for i in 0 ..< MAX_CACHED_IMAGES {
			if app.image_cache[i].state != .Loading && app.image_cache[i].last_used < best_tick {
				best_tick = app.image_cache[i].last_used
				chosen = i
			}
		}
		if chosen < 0 {
			chosen = 0
		}
	}

	old := &app.image_cache[chosen]
	delete(old.att_id)
	delete(old.bytes)
	app.dagda_images[chosen] = {}

	if app.next_image_id < 100 {
		app.next_image_id = 100
	}
	app.next_image_id += 1
	new_id := app.next_image_id

	// Synchronous decode for inline data:image/... URIs so thumbnails appear immediately on frame 1!
	if strings.has_prefix(ce.image_url, "data:image/") {
		raw, img_fmt, dok := decode_data_url_image(ce.image_url, context.allocator)
		if dok && len(raw) > 0 {
			pw, ph, _ := peek_image_dimensions(raw)
			app.image_cache[chosen] = {
				state     = .Ready,
				att_id    = strings.clone(cache_key),
				dagda_id  = new_id,
				format    = img_fmt,
				bytes     = raw,
				nat_w     = pw,
				nat_h     = ph,
				last_used = tick,
			}
			app.dagda_images[chosen] = {
				id          = new_id,
				format      = img_fmt,
				bytes       = raw,
				sampling    = .Smooth,
				async       = false,
				placeholder = app.theme.bg_surface,
				max_width   = 128,
				max_height  = 128,
			}
			sync.mutex_unlock(&app.att_mu)
			return .Ready, new_id
		}
		app.image_cache[chosen] = {
			state     = .Failed,
			att_id    = strings.clone(cache_key),
			dagda_id  = new_id,
			last_used = tick,
		}
		sync.mutex_unlock(&app.att_mu)
		return .Failed, 0
	}

	// Remote HTTP/S3 image URL: fetch asynchronously via existing Fetch_Image worker job.
	app.image_cache[chosen] = {
		state     = .Loading,
		att_id    = strings.clone(cache_key),
		dagda_id  = new_id,
		format    = .PNG,
		last_used = tick,
	}
	sync.mutex_unlock(&app.att_mu)

	enqueue_job(app, {
		kind = .Fetch_Image,
		str1 = "",
		str2 = ce.image_url,
		str3 = "image/png",
		num  = i64(new_id),
	})
	return .Loading, new_id
}

// Opens the native OS Open File dialog to pick an image for Custom Workspace Emoji.
open_custom_emoji_file_dialog :: proc(app: ^Desktop_App) -> bool {
	ok := sdlhost.show_open_dialog(
		{
			title      = "Choose Custom Emoji Image",
			filters    = CEMOJI_FILE_FILTERS[:],
			allow_many = false,
		},
		on_custom_emoji_file_picked,
		app,
	)
	if !ok {
		set_status_banner(app, "Could not open image picker")
		return true
	}
	return false
}

on_custom_emoji_file_picked :: proc(ud: rawptr, res: sdlhost.File_Dialog_Result) -> bool {
	app := (^Desktop_App)(ud)
	if res.status == .Error {
		if res.error_message != "" {
			set_status_banner(app, "Image picker failed: %s", res.error_message)
		} else {
			set_status_banner(app, "Image picker failed")
		}
		return true
	}
	if res.status != .Ok || len(res.paths) == 0 || res.paths[0] == "" {
		return false
	}
	picked := res.paths[0]
	base := filepath.base(picked)
	app.admin_ext.emoji_file_path = ext_copy_into(app.admin_ext.emoji_file_path_buf[:], picked)
	app.admin_ext.emoji_file_name = ext_copy_into(app.admin_ext.emoji_file_name_buf[:], base)
	if strings.trim_space(app.admin_ext.emoji_slug_text) == "" {
		suggested := suggest_emoji_shortcode_from_filename(base, context.temp_allocator)
		if suggested != "" {
			app.admin_ext.emoji_slug_text = ext_copy_into(app.admin_ext.emoji_slug_buf[:], suggested)
		}
	}
	set_status_banner(app, "Selected %s", base)
	return true
}

submit_upload_custom_emoji :: proc(app: ^Desktop_App) -> bool {
	slug, ok := normalize_emoji_shortcode(app.admin_ext.emoji_slug_text, context.temp_allocator)
	if !ok {
		set_status_banner(app, "Shortcode must be 2–32 chars of [a-z0-9_-]")
		return true
	}
	if app.admin_ext.emoji_file_path == "" {
		set_status_banner(app, "Choose an image file (PNG, GIF, WebP, or JPEG) first")
		return true
	}
	if cemoji_exists(app, slug) {
		set_status_banner(app, ":%s: already exists in this workspace", slug)
		return true
	}
	sync.mutex_lock(&app.admin_ext.mu)
	if app.admin_ext.emoji_uploading {
		sync.mutex_unlock(&app.admin_ext.mu)
		return true
	}
	app.admin_ext.emoji_uploading = true
	sync.mutex_unlock(&app.admin_ext.mu)

	enqueue_job(app, {
		kind = .Upload_Custom_Emoji,
		str1 = slug,
		str2 = app.admin_ext.emoji_file_path,
	})
	set_status_banner(app, "Uploading :%s:…", slug)
	return true
}

// Triggers background loads when switching into Archived or Audit tabs.
request_admin_tab_data :: proc(app: ^Desktop_App, tab: Admin_Tab) {
	if tab == .Archived {
		sync.mutex_lock(&app.admin_ext.mu)
		app.admin_ext.archived_loading = true
		sync.mutex_unlock(&app.admin_ext.mu)
		enqueue_job(app, {kind = .Load_Archived_Channels})
	} else if tab == .Audit {
		sync.mutex_lock(&app.admin_ext.mu)
		app.admin_ext.audit_loading = true
		app.admin_ext.audit_forbidden = false
		sync.mutex_unlock(&app.admin_ext.mu)
		enqueue_job(app, {kind = .Load_Audit_Logs})
	}
}

// Worker handlers invoked from worker.odin.
worker_load_archived_channels :: proc(app: ^Desktop_App) {
	ws_id := app.api.workspace_id
	if ws_id == "" {
		sync.mutex_lock(&app.admin_ext.mu)
		app.admin_ext.archived_loading = false
		sync.mutex_unlock(&app.admin_ext.mu)
		_ = sdlhost.request_rebuild(app.rebuild_handle)
		return
	}
	items, err := client.api_list_archived_channels(&app.api, ws_id, context.temp_allocator)
	sync.mutex_lock(&app.admin_ext.mu)
	app.admin_ext.archived_loading = false
	app.admin_ext.archived_loaded = true
	if err == "" {
		clear_archived_locked(&app.admin_ext)
		for ch in items {
			append(&app.admin_ext.archived_channels, clone_channel(ch))
		}
	}
	sync.mutex_unlock(&app.admin_ext.mu)
	if err != "" {
		set_status_banner(app, "Failed to load archived channels: %s", err)
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_unarchive_channel :: proc(app: ^Desktop_App, ch_id, ch_name: string) {
	if ch_id == "" {
		return
	}
	ch, err := client.api_unarchive_channel(&app.api, ch_id)
	if err != "" {
		set_status_banner(app, "Restore failed: %s", err)
		_ = sdlhost.request_rebuild(app.rebuild_handle)
		return
	}

	sync.mutex_lock(&app.admin_ext.mu)
	for i := len(app.admin_ext.archived_channels) - 1; i >= 0; i -= 1 {
		if app.admin_ext.archived_channels[i].id == ch_id {
			free_channel(&app.admin_ext.archived_channels[i])
			ordered_remove(&app.admin_ext.archived_channels, i)
		}
	}
	sync.mutex_unlock(&app.admin_ext.mu)

	sync.mutex_lock(&app.client_state.mu)
	exists := false
	for &existing in app.client_state.channels {
		if existing.id == ch.id {
			existing.archived_at = 0
			existing.name = ch.name
			existing.topic = ch.topic
			exists = true
			break
		}
	}
	if !exists && ch.id != "" {
		append(&app.client_state.channels, ch)
	}
	sync.atomic_add(&app.client_state.version, 1)
	sync.mutex_unlock(&app.client_state.mu)

	if sync.atomic_load(&app.ws_started) && ch.id != "" {
		client.ws_client_subscribe(&app.ws, {ch.id})
	}
	disp := ch.name if ch.name != "" else ch_name
	set_status_banner(app, "Restored #%s", disp)
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_load_audit_logs :: proc(app: ^Desktop_App) {
	ws_id := app.api.workspace_id
	if ws_id == "" {
		sync.mutex_lock(&app.admin_ext.mu)
		app.admin_ext.audit_loading = false
		sync.mutex_unlock(&app.admin_ext.mu)
		_ = sdlhost.request_rebuild(app.rebuild_handle)
		return
	}
	entries, err := client.api_list_audit_logs(&app.api, ws_id, limit = 50, allocator = context.temp_allocator)
	sync.mutex_lock(&app.admin_ext.mu)
	app.admin_ext.audit_loading = false
	app.admin_ext.audit_loaded = true
	if err == "" {
		app.admin_ext.audit_forbidden = false
		clear_audit_locked(&app.admin_ext)
		for e in entries {
			append(&app.admin_ext.audit_logs, clone_audit_entry(e))
		}
	} else if strings.contains(strings.to_lower(err, context.temp_allocator), "forbidden") || strings.contains(err, "403") {
		app.admin_ext.audit_forbidden = true
		clear_audit_locked(&app.admin_ext)
	}
	sync.mutex_unlock(&app.admin_ext.mu)
	if err != "" && !strings.contains(strings.to_lower(err, context.temp_allocator), "forbidden") && !strings.contains(err, "403") {
		set_status_banner(app, "Audit log error: %s", err)
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_upload_custom_emoji :: proc(app: ^Desktop_App, slug, path: string) {
	defer {
		sync.mutex_lock(&app.admin_ext.mu)
		app.admin_ext.emoji_uploading = false
		sync.mutex_unlock(&app.admin_ext.mu)
		_ = sdlhost.request_rebuild(app.rebuild_handle)
	}
	ws_id := app.api.workspace_id
	if ws_id == "" || slug == "" || path == "" {
		return
	}
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil || len(data) == 0 {
		set_status_banner(app, "Could not read emoji image: %s", filepath.base(path))
		return
	}
	if len(data) > CEMOJI_MAX_UPLOAD_BYTES {
		set_status_banner(app, "Emoji image exceeds 2 MB limit")
		return
	}
	filename := filepath.base(path)
	mime, _, fmt_ok := cemoji_detect_image(data, filename)
	if !fmt_ok {
		set_status_banner(app, "Choose a PNG, GIF, WebP, or JPEG image")
		return
	}

	created: protocol.Custom_Emoji
	err := ""
	data_url := encode_image_data_url(data, mime, context.temp_allocator)
	if len(data_url) <= CEMOJI_MAX_DATA_URL_BYTES {
		res, cerr := client.api_create_custom_emoji_data_url(&app.api, ws_id, slug, data_url)
		created = res.emoji
		err = cerr
	} else {
		ce, uerr := client.api_create_custom_emoji_upload(&app.api, ws_id, slug, filename, mime, data)
		created = ce
		err = uerr
	}

	if err != "" {
		set_status_banner(app, "Emoji upload failed: %s", err)
		return
	}

	if created.shortcode != "" {
		sync.mutex_lock(&app.client_state.mu)
		if created.shortcode in app.client_state.custom_emoji {
			app.client_state.custom_emoji[created.shortcode] = created
		} else {
			app.client_state.custom_emoji[strings.clone(created.shortcode)] = created
		}
		sync.atomic_add(&app.client_state.version, 1)
		sync.mutex_unlock(&app.client_state.mu)
	}
	sync.mutex_lock(&app.admin_ext.mu)
	app.admin_ext.emoji_clear_form = true
	sync.mutex_unlock(&app.admin_ext.mu)
	set_status_banner(app, "Added custom emoji :%s:", created.shortcode != "" ? created.shortcode : slug)
}

worker_delete_custom_emoji :: proc(app: ^Desktop_App, slug: string) {
	ws_id := app.api.workspace_id
	if ws_id == "" || slug == "" {
		return
	}
	err := client.api_delete_custom_emoji(&app.api, ws_id, slug)
	if err != "" {
		set_status_banner(app, "Delete emoji failed: %s", err)
		_ = sdlhost.request_rebuild(app.rebuild_handle)
		return
	}
	sync.mutex_lock(&app.client_state.mu)
	delete_key(&app.client_state.custom_emoji, slug)
	sync.atomic_add(&app.client_state.version, 1)
	sync.mutex_unlock(&app.client_state.mu)
	set_status_banner(app, "Removed :%s:", slug)
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

// Handles all click actions for Archived Channels, Audit Log, and Custom Emoji tabs.
handle_admin_ext_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	switch id {
	case ID_ADMIN_TAB_ARCHIVED:
		app.admin_tab = .Archived
		request_admin_tab_data(app, .Archived)
		return true
	case ID_ADMIN_TAB_AUDIT:
		app.admin_tab = .Audit
		request_admin_tab_data(app, .Audit)
		return true
	case ID_ADMIN_TAB_EMOJI:
		app.admin_tab = .Emoji
		return true
	case ID_ARCH_REFRESH:
		request_admin_tab_data(app, .Archived)
		return true
	case ID_AUDIT_REFRESH:
		request_admin_tab_data(app, .Audit)
		return true
	case ID_CEMOJI_PICK_BTN:
		return open_custom_emoji_file_dialog(app)
	case ID_CEMOJI_UPLOAD_BTN:
		return submit_upload_custom_emoji(app)
	}

	if id >= ID_ARCH_RESTORE_BASE && id < ID_ARCH_RESTORE_BASE + dagda.Object_Id(app.admin_ext.archived_row_count) {
		idx := int(id - ID_ARCH_RESTORE_BASE)
		cid := string(app.admin_ext.archived_row_id_bufs[idx][:app.admin_ext.archived_row_id_lens[idx]])
		cname := string(app.admin_ext.archived_row_ch_bufs[idx][:app.admin_ext.archived_row_ch_lens[idx]])
		if cid != "" {
			enqueue_job(app, {kind = .Unarchive_Channel, str1 = cid, str2 = cname})
			return true
		}
	}

	if id >= ID_CEMOJI_DEL_BASE && id < ID_CEMOJI_DEL_BASE + dagda.Object_Id(app.admin_ext.emoji_row_count) {
		idx := int(id - ID_CEMOJI_DEL_BASE)
		slug := string(app.admin_ext.emoji_row_slug_bufs[idx][:app.admin_ext.emoji_row_slug_lens[idx]])
		if slug != "" {
			enqueue_job(app, {kind = .Delete_Custom_Emoji, str1 = slug})
			return true
		}
	}

	return false
}

// Renders the 5-tab segmented bar cleanly inside 344pt (or compact 300pt) with zero clipping.
// Labels are placed directly on .Button elements (never .Label on top of .Button).
build_admin_tab_bar :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, cur_y, iw: f32) -> f32 {
	t := app.theme
	tab_bar_h: f32 = 34
	add_rect(app, c, ID_ADMIN_TAB_BAR, "admin.tab_bar", {x, cur_y, iw, tab_bar_h}, t.bg_surface, t.border, 1, 8)

	gap: f32 = 2
	inner_x := x + 3
	inner_w := iw - 6
	avail := inner_w - gap * 4

	w_agents   := math.floor(avail * 0.195)
	w_archived := math.floor(avail * 0.230)
	w_audit    := math.floor(avail * 0.165)
	w_emoji    := math.floor(avail * 0.175)
	w_settings := max(avail - w_agents - w_archived - w_audit - w_emoji, 44)

	Tab_Spec :: struct {
		id:    dagda.Object_Id,
		role:  string,
		label: string,
		tab:   Admin_Tab,
		w:     f32,
	}
	tabs := [5]Tab_Spec{
		{ID_ADMIN_TAB_AGENTS,   "admin.tab_agents",   "Agents",   .Agents,   w_agents},
		{ID_ADMIN_TAB_ARCHIVED, "admin.tab_archived", "Archived", .Archived, w_archived},
		{ID_ADMIN_TAB_AUDIT,    "admin.tab_audit",    "Audit",    .Audit,    w_audit},
		{ID_ADMIN_TAB_EMOJI,    "admin.tab_emoji",    "Emoji",    .Emoji,    w_emoji},
		{ID_ADMIN_TAB_SETTINGS, "admin.tab_settings", "Settings", .Settings, w_settings},
	}

	tx := inner_x
	for spec in tabs {
		sel := app.admin_tab == spec.tab
		add_button(app, c, spec.id, spec.role, spec.label, {tx, cur_y + 3, spec.w, tab_bar_h - 6}, {
			fill          = sel ? t.bg_active : t.bg_surface,
			hover         = t.bg_hover,
			border        = sel ? t.accent : t.bg_surface,
			text          = sel ? t.text_primary : t.text_secondary,
			corner_radius = 6,
			font_size     = 11,
		})
		tx += spec.w + gap
	}
	return cur_y + tab_bar_h + 12
}

// Tab: Archived Channels (lists archived channels with Restore button for owners/admins).
build_admin_archived_tab :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, start_y, iw, max_bottom: f32, is_admin: bool) {
	t := app.theme
	cur_y := start_y
	now_ts := protocol.now_unix()

	sync.mutex_lock(&app.admin_ext.mu)
	loading := app.admin_ext.archived_loading
	ch_snap := make([dynamic]protocol.Channel, 0, len(app.admin_ext.archived_channels), context.temp_allocator)
	for ch in app.admin_ext.archived_channels {
		append(&ch_snap, ch)
	}
	sync.mutex_unlock(&app.admin_ext.mu)

	// Header row + Refresh button
	ref_w: f32 = 64
	hdr_s := fmt.bprintf(app.admin_ext.archived_hdr_buf[:], "ARCHIVED CHANNELS (%d)", len(ch_snap))
	add_label(app, c, ID_ARCH_HDR, "admin.archived_hdr", hdr_s, {x + 2, cur_y + 4, iw - ref_w - 10, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	add_button(app, c, ID_ARCH_REFRESH, "admin.archived_refresh", loading ? "…" : "Refresh", {x + iw - ref_w, cur_y, ref_w, 26}, {
		fill          = t.bg_surface,
		hover         = t.bg_hover,
		border        = t.border,
		text          = t.text_secondary,
		corner_radius = 6,
		font_size     = 11,
	})
	cur_y += 30

	sub_txt := "Restore archived channels back to the sidebar." if is_admin else "Only owners & admins can restore archived channels."
	add_label(app, c, ID_ARCH_SUB, "admin.archived_sub", sub_txt, {x + 2, cur_y, iw - 4, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cur_y += 24

	app.admin_ext.archived_row_count = 0

	if loading && len(ch_snap) == 0 {
		add_label(app, c, ID_ARCH_EMPTY, "admin.archived_loading", "Loading archived channels…", {x + 2, cur_y + 4, iw - 4, 22}, {
			box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		return
	}
	if len(ch_snap) == 0 {
		add_label(app, c, ID_ARCH_EMPTY, "admin.archived_empty", "No archived channels in this workspace.", {x + 2, cur_y + 4, iw - 4, 22}, {
			box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		return
	}

	for ch in ch_snap {
		row_h: f32 = 58
		if app.admin_ext.archived_row_count >= MAX_ADMIN_ARCHIVED || cur_y + row_h > max_bottom {
			break
		}
		idx := app.admin_ext.archived_row_count
		id_n := min(len(ch.id), len(app.admin_ext.archived_row_id_bufs[idx]))
		copy(app.admin_ext.archived_row_id_bufs[idx][:id_n], ch.id[:id_n])
		app.admin_ext.archived_row_id_lens[idx] = id_n
		ch_n := min(len(ch.name), len(app.admin_ext.archived_row_ch_bufs[idx]))
		copy(app.admin_ext.archived_row_ch_bufs[idx][:ch_n], ch.name[:ch_n])
		app.admin_ext.archived_row_ch_lens[idx] = ch_n
		app.admin_ext.archived_row_count += 1

		add_rect(app, c, ID_ARCH_CARD_BASE + dagda.Object_Id(idx), "admin.archived_card", {x, cur_y, iw, row_h}, t.bg_card, t.border, 1, 8)

		right_rx := x + iw - 10
		if is_admin {
			res_w: f32 = 62
			right_rx -= res_w
			add_button(app, c, ID_ARCH_RESTORE_BASE + dagda.Object_Id(idx), "admin.archived_restore", "Restore", {right_rx, cur_y + 16, res_w, 26}, {
				fill          = t.accent_soft,
				hover         = t.bg_active,
				border        = t.accent,
				text          = t.accent_hover,
				corner_radius = 6,
				font_size     = 11,
			})
			right_rx -= 8
		}

		text_x := x + 12
		text_w := max(right_rx - text_x, 80)
		max_chars := max(int(text_w / 7), 12)
		prefix := "🔒 " if ch.kind == "private" else "# "
		name_s := fmt.bprintf(app.admin_ext.archived_row_name_bufs[idx][:], "%s%s", prefix, truncate_preview(ch.name, max_chars))

		ts_buf: [32]u8
		ts_s := format_relative_or_hhmm(ts_buf[:], ch.archived_at, now_ts)
		meta_raw: string
		if ch.topic != "" {
			meta_raw = fmt.tprintf("%s · %s", ch.topic, ts_s)
		} else {
			meta_raw = fmt.tprintf("Archived %s", ts_s)
		}
		meta_s := fmt.bprintf(app.admin_ext.archived_row_meta_bufs[idx][:], "%s", truncate_preview(meta_raw, max_chars + 6))

		add_label(app, c, ID_ARCH_NAME_BASE + dagda.Object_Id(idx), "admin.archived_name", name_s, {text_x, cur_y + 8, text_w, 20}, {
			box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
		})
		add_label(app, c, ID_ARCH_META_BASE + dagda.Object_Id(idx), "admin.archived_meta", meta_s, {text_x, cur_y + 30, text_w, 18}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		cur_y += row_h + 8
	}
}

// Tab: Workspace Audit Log (displays reverse-chronological governance & moderation events).
build_admin_audit_tab :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, start_y, iw, max_bottom: f32, is_admin: bool) {
	t := app.theme
	cur_y := start_y
	now_ts := protocol.now_unix()

	sync.mutex_lock(&app.admin_ext.mu)
	loading := app.admin_ext.audit_loading
	forbidden := app.admin_ext.audit_forbidden
	entries := make([dynamic]protocol.Audit_Log_Entry, 0, len(app.admin_ext.audit_logs), context.temp_allocator)
	for e in app.admin_ext.audit_logs {
		append(&entries, e)
	}
	sync.mutex_unlock(&app.admin_ext.mu)

	// Snapshot actor display names for resolving actor_id -> clean readable name.
	sync.mutex_lock(&app.client_state.mu)
	actor_names := make(map[string]string, len(app.client_state.actors), context.temp_allocator)
	for a in app.client_state.actors {
		label := a.display_name if a.display_name != "" else fmt.tprintf("@%s", a.handle)
		actor_names[a.id] = strings.clone(label, context.temp_allocator)
	}
	sync.mutex_unlock(&app.client_state.mu)

	ref_w: f32 = 64
	hdr_s := fmt.bprintf(app.admin_ext.audit_hdr_buf[:], "AUDIT LOG (%d)", len(entries))
	add_label(app, c, ID_AUDIT_HDR, "admin.audit_hdr", hdr_s, {x + 2, cur_y + 4, iw - ref_w - 10, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	add_button(app, c, ID_AUDIT_REFRESH, "admin.audit_refresh", loading ? "…" : "Refresh", {x + iw - ref_w, cur_y, ref_w, 26}, {
		fill          = t.bg_surface,
		hover         = t.bg_hover,
		border        = t.border,
		text          = t.text_secondary,
		corner_radius = 6,
		font_size     = 11,
	})
	cur_y += 30

	add_label(app, c, ID_AUDIT_SUB, "admin.audit_sub", "Moderation, channel archival, agents & renames.", {x + 2, cur_y, iw - 4, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cur_y += 24

	if !is_admin || forbidden {
		card_h: f32 = 64
		add_rect(app, c, ID_AUDIT_FORB_CARD, "admin.audit_forbidden_card", {x, cur_y, iw, card_h}, t.bg_card, t.amber_star, 1, 8)
		add_label(app, c, ID_AUDIT_EMPTY, "admin.audit_forbidden", "Workspace admin or owner role is required to view the audit log.", {x + 12 - 16, cur_y + 10 - 12, iw - 24 + 32, card_h - 16 + 24}, {
			box = .None, color = t.amber_star, font_size = 12, align = .Left, valign = .Top, inset = 0,
		}, rich = true)
		if c.wrap_n < MAX_WRAP {
			app.wrap_targets[c.wrap_n] = ID_AUDIT_EMPTY
			c.wrap_n += 1
		}
		return
	}

	if loading && len(entries) == 0 {
		add_label(app, c, ID_AUDIT_EMPTY, "admin.audit_loading", "Loading audit log…", {x + 2, cur_y + 4, iw - 4, 22}, {
			box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		return
	}
	if len(entries) == 0 {
		add_label(app, c, ID_AUDIT_EMPTY, "admin.audit_empty", "No audit events recorded yet.", {x + 2, cur_y + 4, iw - 4, 22}, {
			box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		return
	}

	for idx in 0 ..< min(len(entries), MAX_ADMIN_AUDIT) {
		row_h: f32 = 58
		if cur_y + row_h > max_bottom {
			break
		}
		e := entries[idx]
		act_lbl, tone := audit_action_meta(e.action)
		act_color := t.accent_hover
		switch tone {
		case .Ok:      act_color = t.online_green
		case .Warn:    act_color = t.amber_star
		case .Danger:  act_color = t.danger
		case .Neutral: act_color = t.accent_hover
		}

		add_rect(app, c, ID_AUDIT_CARD_BASE + dagda.Object_Id(idx), "admin.audit_card", {x, cur_y, iw, row_h}, t.bg_card, t.border, 1, 8)

		time_w: f32 = 60
		time_s := format_relative_or_hhmm(app.admin_ext.audit_time_bufs[idx][:], e.created_at, now_ts)
		add_label(app, c, ID_AUDIT_TIME_BASE + dagda.Object_Id(idx), "admin.audit_time", time_s, {x + iw - time_w - 10, cur_y + 8, time_w, 19}, {
			box = .None, color = t.text_muted, font_size = 10, align = .Right, valign = .Middle, inset = 2,
		})

		actor_disp := actor_names[e.actor_id]
		if actor_disp == "" {
			actor_disp = e.actor_id
		}
		top_w := max(iw - time_w - 28, 120)
		top_raw := fmt.tprintf("%s · %s", act_lbl, actor_disp)
		top_s := fmt.bprintf(app.admin_ext.audit_action_bufs[idx][:], "%s", truncate_preview(top_raw, max(int(top_w / 6.2), 16)))
		add_label(app, c, ID_AUDIT_ACTION_BASE + dagda.Object_Id(idx), "admin.audit_action", top_s, {x + 12, cur_y + 7, top_w, 20}, {
			box = .None, color = act_color, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})

		det_raw := e.detail if e.detail != "" else e.target_id
		if det_raw == "" {
			det_raw = e.action
		} else if e.target_id != "" && !strings.contains(det_raw, e.target_id) && len(det_raw) < 28 {
			det_raw = fmt.tprintf("%s · %s", det_raw, e.target_id)
		}
		det_w := iw - 24
		det_s := fmt.bprintf(app.admin_ext.audit_detail_bufs[idx][:], "%s", truncate_preview(det_raw, max(int(det_w / 6.6), 18)))
		add_label(app, c, ID_AUDIT_DETAIL_BASE + dagda.Object_Id(idx), "admin.audit_detail", det_s, {x + 12, cur_y + 30, det_w, 20}, {
			box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})

		cur_y += row_h + 7
	}
}

// Tab: Custom Workspace Emoji (upload form + list with thumbnails, :slug:, and Delete).
build_admin_emoji_tab :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	x, start_y, iw, max_bottom: f32,
	me: protocol.Actor,
	has_me, is_admin: bool,
) {
	t := app.theme
	cur_y := start_y
	cpad: f32 = 12
	ciw := iw - cpad * 2

	sync.mutex_lock(&app.admin_ext.mu)
	uploading := app.admin_ext.emoji_uploading
	should_clear := app.admin_ext.emoji_clear_form
	app.admin_ext.emoji_clear_form = false
	sync.mutex_unlock(&app.admin_ext.mu)
	if should_clear {
		app.admin_ext.emoji_slug_text = ext_copy_into(app.admin_ext.emoji_slug_buf[:], "")
		app.admin_ext.emoji_file_path = ext_copy_into(app.admin_ext.emoji_file_path_buf[:], "")
		app.admin_ext.emoji_file_name = ext_copy_into(app.admin_ext.emoji_file_name_buf[:], "")
	}

	// 1. Add Custom Emoji Form Card.
	form_h: f32 = 178
	add_rect(app, c, ID_CEMOJI_FORM_CARD, "cemoji.form_card", {x, cur_y, iw, form_h}, t.bg_card, t.border, 1, 9)
	add_label(app, c, ID_CEMOJI_FORM_TITLE, "cemoji.form_title", "Add Custom Emoji", {x + cpad, cur_y + 10, ciw, 20}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_CEMOJI_SLUG_LBL, "cemoji.slug_label", "Shortcode (use as :slug:)", {x + cpad, cur_y + 33, ciw, 16}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	add_el(app, c, {
		info   = {id = ID_CEMOJI_SLUG_FLD, role = "cemoji.slug_input"},
		kind   = .Label,
		text   = app.admin_ext.emoji_slug_text,
		bounds = {x + cpad, cur_y + 51, ciw, 34},
	})

	pick_w: f32 = 118
	add_button(app, c, ID_CEMOJI_PICK_BTN, "cemoji.pick_btn", "Choose Image…", {x + cpad, cur_y + 93, pick_w, 32}, {
		fill          = t.bg_surface,
		hover         = t.bg_hover,
		border        = t.border,
		text          = t.text_primary,
		corner_radius = 7,
		font_size     = 11,
	})

	file_lbl_w := max(ciw - pick_w - 8, 60)
	file_txt: string
	if app.admin_ext.emoji_file_name != "" {
		file_txt = fmt.bprintf(app.admin_ext.emoji_file_lbl_buf[:], "%s", truncate_preview(app.admin_ext.emoji_file_name, max(int(file_lbl_w / 6.8), 10)))
	} else {
		file_txt = fmt.bprintf(app.admin_ext.emoji_file_lbl_buf[:], "PNG, GIF, WebP or JPEG")
	}
	add_label(app, c, ID_CEMOJI_FILE_LBL, "cemoji.file_label", file_txt, {x + cpad + pick_w + 8, cur_y + 93, file_lbl_w, 32}, {
		box = .None, color = app.admin_ext.emoji_file_name != "" ? t.text_primary : t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})

	can_submit := !uploading && strings.trim_space(app.admin_ext.emoji_slug_text) != "" && app.admin_ext.emoji_file_path != ""
	up_lbl := "Uploading…" if uploading else "Upload Emoji"
	add_button(app, c, ID_CEMOJI_UPLOAD_BTN, "cemoji.upload_btn", up_lbl, {x + cpad, cur_y + 133, ciw, 34}, {
		fill          = can_submit ? t.accent : t.bg_surface,
		hover         = can_submit ? t.accent_hover : t.bg_hover,
		border        = can_submit ? t.accent : t.border,
		text          = can_submit ? dagda.Color{255, 255, 255, 255} : t.text_muted,
		corner_radius = 7,
		font_size     = 12,
	})
	cur_y += form_h + 14

	// 2. Workspace Custom Emoji List.
	items := cemoji_collect_sorted(app, context.temp_allocator)
	hdr_s := fmt.bprintf(app.admin_ext.emoji_list_hdr_buf[:], "WORKSPACE EMOJI (%d)", len(items))
	add_label(app, c, ID_CEMOJI_LIST_HDR, "cemoji.list_hdr", hdr_s, {x + 2, cur_y, iw - 4, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cur_y += 24

	app.admin_ext.emoji_row_count = 0
	if len(items) == 0 {
		add_label(app, c, ID_CEMOJI_EMPTY_LBL, "cemoji.empty", "No custom emoji yet. Upload one above!", {x + 2, cur_y, iw - 4, 22}, {
			box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		return
	}

	// Snapshot creator display names.
	sync.mutex_lock(&app.client_state.mu)
	actor_names := make(map[string]string, len(app.client_state.actors), context.temp_allocator)
	for a in app.client_state.actors {
		actor_names[a.id] = strings.clone(a.display_name != "" ? a.display_name : a.handle, context.temp_allocator)
	}
	sync.mutex_unlock(&app.client_state.mu)

	for ce in items {
		row_h: f32 = 50
		if app.admin_ext.emoji_row_count >= MAX_ADMIN_EMOJI || cur_y + row_h > max_bottom {
			break
		}
		idx := app.admin_ext.emoji_row_count
		sn := min(len(ce.shortcode), len(app.admin_ext.emoji_row_slug_bufs[idx]))
		copy(app.admin_ext.emoji_row_slug_bufs[idx][:sn], ce.shortcode[:sn])
		app.admin_ext.emoji_row_slug_lens[idx] = sn
		app.admin_ext.emoji_row_count += 1

		add_rect(app, c, ID_CEMOJI_CARD_BASE + dagda.Object_Id(idx), "cemoji.row_card", {x, cur_y, iw, row_h}, t.bg_card, t.border, 1, 8)

		// Thumbnail preview (28x28 rounded .Image when cached/decoded, fallback accent chip rect).
		thumb_id := ID_CEMOJI_THUMB_BASE + dagda.Object_Id(idx)
		thumb_rect := dagda.Rect{x + 10, cur_y + 11, 28, 28}
		img_st, img_did := cemoji_cache_get_or_request(app, ce)
		if img_st == .Ready && img_did != 0 {
			add_el(app, c, {info = {id = thumb_id, role = "cemoji.thumb"}, kind = .Image, bounds = thumb_rect})
			if c.gr_n < MAX_GRAPHICS {
				app.graphics[c.gr_n] = {
					id            = thumb_id,
					image_id      = img_did,
					image_fit     = .Fit,
					corner_radius = 6,
				}
				c.gr_n += 1
			}
		} else {
			add_rect(app, c, thumb_id, "cemoji.thumb_placeholder", thumb_rect, t.accent_soft, t.accent, 1, 6)
		}

		right_rx := x + iw - 10
		can_delete := has_me && (is_admin || ce.created_by == me.id)
		if can_delete {
			del_w: f32 = 54
			right_rx -= del_w
			add_button(app, c, ID_CEMOJI_DEL_BASE + dagda.Object_Id(idx), "cemoji.delete_btn", "Delete", {right_rx, cur_y + 12, del_w, 26}, {
				fill          = t.bg_surface,
				hover         = t.bg_hover,
				border        = t.danger,
				text          = t.danger,
				corner_radius = 6,
				font_size     = 11,
			})
			right_rx -= 8
		}

		text_x := x + 46
		text_w := max(right_rx - text_x, 80)
		max_chars := max(int(text_w / 7), 12)
		code_s := fmt.bprintf(app.admin_ext.emoji_row_code_bufs[idx][:], ":%s:", truncate_preview(ce.shortcode, max_chars))
		creator := actor_names[ce.created_by]
		if creator == "" {
			creator = ce.created_by
		}
		meta_raw := fmt.tprintf("Added by %s", creator != "" ? creator : "member")
		meta_s := fmt.bprintf(app.admin_ext.emoji_row_meta_bufs[idx][:], "%s", truncate_preview(meta_raw, max_chars + 4))

		add_label(app, c, ID_CEMOJI_CODE_BASE + dagda.Object_Id(idx), "cemoji.shortcode", code_s, {text_x, cur_y + 5, text_w, 22}, {
			box = .None, color = t.accent_hover, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		add_label(app, c, ID_CEMOJI_META_BASE + dagda.Object_Id(idx), "cemoji.creator", meta_s, {text_x, cur_y + 27, text_w, 17}, {
			box = .None, color = t.text_muted, font_size = 10, align = .Left, valign = .Middle, inset = 0,
		})

		cur_y += row_h + 7
	}
}

// Appends up to MAX_PICKER_CUSTOM_EMOJI workspace custom emoji into the reaction picker popover.
// Returns the added height and counts added to `content_n` / `item_n`.
append_custom_emoji_to_reaction_picker :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	pad, start_y, pop_w: f32,
	content_n, item_n: ^int,
) -> f32 {
	t := app.theme
	items := cemoji_collect_sorted(app, context.temp_allocator)
	app.admin_ext.rx_custom_count = 0
	if len(items) == 0 {
		return 0
	}

	cur_y := start_y + 4
	hdr_h: f32 = 20
	add_label(app, c, ID_CEMOJI_RX_HDR, "emoji_picker.custom_header", "Workspace custom", {pad + 2, cur_y, pop_w - 2 * pad - 4, hdr_h - 2}, {
		box = .None, color = t.text_muted, font_size = 10, align = .Left, valign = .Middle, inset = 0,
	})
	app.emoji_picker_content[content_n^] = ID_CEMOJI_RX_HDR
	content_n^ += 1
	cur_y += hdr_h

	cols :: 2
	cell_w := math.floor((pop_w - 2 * pad - 4) / f32(cols))
	cell_h: f32 = 26
	count := min(len(items), MAX_PICKER_CUSTOM_EMOJI)
	for k in 0 ..< count {
		sc := items[k].shortcode
		sn := min(len(sc), len(app.admin_ext.rx_custom_slugs[k]))
		copy(app.admin_ext.rx_custom_slugs[k][:sn], sc[:sn])
		app.admin_ext.rx_custom_lens[k] = sn
		lbl := fmt.bprintf(app.admin_ext.rx_custom_labels[k][:], ":%s:", truncate_preview(sc, 12))

		col := k % cols
		row := k / cols
		ex := pad + f32(col) * (cell_w + 4)
		ey := cur_y + f32(row) * cell_h
		eid := ID_CEMOJI_RX_BASE + dagda.Object_Id(k)
		add_label(app, c, eid, "emoji_picker.custom_option", lbl, {ex, ey, cell_w, cell_h}, {
			box = .None, color = t.accent_hover, font_size = 11, align = .Left, valign = .Middle, inset = 6,
		})
		app.emoji_picker_content[content_n^] = eid
		content_n^ += 1
		app.emoji_picker_items[item_n^] = eid
		item_n^ += 1
		app.admin_ext.rx_custom_count += 1
	}

	rows := (count + cols - 1) / cols
	return 4 + hdr_h + f32(rows) * cell_h
}
