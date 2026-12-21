package main

// Profile pictures: loading, caching and drawing actor.avatar_url, plus the
// "Change photo…" / "Remove photo" controls in the Status panel.
//
// Reserved Object_Id range: 8_200 .. 8_299.
//   8_200 .. 8_247  message author photo, one per visible row (MAX_VISIBLE_MSGS = 48)
//   8_250 .. 8_255  Status panel "Profile photo" card
// Every other avatar site keeps its existing background-rect ID: when the photo is
// ready that element is emitted as an .Image instead of a .Rectangle.
//
// Pictures are cached separately from attachment previews (so a channel full of
// images can't push faces out) in MAX_AVATAR_IMAGES trailing slots of
// app.dagda_images, decoded asynchronously, shrunk to 128 px and drawn with Cover
// and a corner radius, so a square bound with radius = size/2 is a circle.
// Until a picture has loaded, or if it fails, the coloured initials are drawn.

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:httpclient"
import "awen:protocol"

ID_MSG_AVATAR_IMG_BASE :: dagda.Object_Id(8_200) // 8_200 .. 8_247
ID_PHOTO_CARD          :: dagda.Object_Id(8_250)
ID_PHOTO_TITLE         :: dagda.Object_Id(8_251)
ID_PHOTO_PREVIEW       :: dagda.Object_Id(8_252)
ID_PHOTO_PREVIEW_TXT   :: dagda.Object_Id(8_253)
ID_PHOTO_CHANGE_BTN    :: dagda.Object_Id(8_254)
ID_PHOTO_REMOVE_BTN    :: dagda.Object_Id(8_255)

MAX_AVATAR_IMAGES     :: 48
AVATAR_IMG_SLOT_BASE  :: MAX_CACHED_IMAGES + NUM_UI_ICONS + 1
MAX_AVATAR_FILE_BYTES :: 2 * 1024 * 1024
AVATAR_RETRY_SECS     :: 120
PHOTO_CARD_H          :: f32(76)

Cached_Avatar :: struct {
	state:     Image_Fetch_State,
	url:       string,
	dagda_id:  u64,
	format:    Image_Source_Format,
	bytes:     []u8,
	last_used: u64, // frame number
	failed_at: i64,
}

Avatar_State :: struct {
	cache:     [MAX_AVATAR_IMAGES]Cached_Avatar, // guarded by app.att_mu
	frame:     u64,
	// Per-frame snapshot of actor id -> avatar_url (temp allocator), so draw sites
	// don't need the client state lock.
	urls:      map[string]string,
	me_url:    string,
	uploading: bool,
}

@(private = "file")
AVATAR_FILE_FILTERS := [?]sdlhost.File_Dialog_Filter{
	{name = "Images", pattern = "png;jpg;jpeg;webp;gif"},
}

avatar_sniff_format :: proc(data: []u8) -> (format: Image_Source_Format, mime: string, ok: bool) {
	if len(data) >= 8 &&
	   data[0] == 0x89 && data[1] == 'P' && data[2] == 'N' && data[3] == 'G' &&
	   data[4] == 0x0D && data[5] == 0x0A && data[6] == 0x1A && data[7] == 0x0A {
		return .PNG, "image/png", true
	}
	if len(data) >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF {
		return .JPEG, "image/jpeg", true
	}
	if len(data) >= 6 &&
	   data[0] == 'G' && data[1] == 'I' && data[2] == 'F' && data[3] == '8' &&
	   (data[4] == '7' || data[4] == '9') && data[5] == 'a' {
		return .GIF, "image/gif", true
	}
	if len(data) >= 12 &&
	   data[0] == 'R' && data[1] == 'I' && data[2] == 'F' && data[3] == 'F' &&
	   data[8] == 'W' && data[9] == 'E' && data[10] == 'B' && data[11] == 'P' {
		return .WebP, "image/webp", true
	}
	return .PNG, "", false
}

// Call once per frame before any avatar is drawn: snapshots avatar URLs and
// publishes ready pictures into app.dagda_images.
avatar_frame_begin :: proc(app: ^Desktop_App) {
	av := &app.avatars
	av.frame += 1
	av.urls = make(map[string]string, 16, context.temp_allocator)
	av.me_url = ""

	sync.mutex_lock(&app.client_state.mu)
	for a in app.client_state.actors {
		if a.avatar_url != "" {
			av.urls[strings.clone(a.id, context.temp_allocator)] = strings.clone(a.avatar_url, context.temp_allocator)
		}
	}
	if app.client_state.has_me && app.client_state.me.avatar_url != "" {
		av.me_url = strings.clone(app.client_state.me.avatar_url, context.temp_allocator)
		av.urls[strings.clone(app.client_state.me.id, context.temp_allocator)] = av.me_url
	}
	sync.mutex_unlock(&app.client_state.mu)

	sync.mutex_lock(&app.att_mu)
	for i in 0 ..< MAX_AVATAR_IMAGES {
		slot := av.cache[i]
		if slot.state == .Ready && slot.dagda_id != 0 && len(slot.bytes) > 0 {
			app.dagda_images[AVATAR_IMG_SLOT_BASE + i] = {
				id          = slot.dagda_id,
				format      = slot.format,
				bytes       = slot.bytes,
				sampling    = .Smooth,
				async       = true,
				placeholder = app.theme.bg_hover,
				max_width   = 128,
				max_height  = 128,
			}
		} else {
			app.dagda_images[AVATAR_IMG_SLOT_BASE + i] = {}
		}
	}
	sync.mutex_unlock(&app.att_mu)
}

avatar_url_for :: proc(app: ^Desktop_App, actor_id: string) -> string {
	if actor_id == "" || app.avatars.urls == nil {
		return ""
	}
	return app.avatars.urls[actor_id] or_else ""
}

// Returns the Dagda image id for a loaded picture, or 0 while it loads, after it
// failed, or when the cache has no room this frame. Starts a fetch when needed.
avatar_image_id :: proc(app: ^Desktop_App, url: string) -> u64 {
	if url == "" {
		return 0
	}
	av := &app.avatars
	now := protocol.now_unix()

	sync.mutex_lock(&app.att_mu)
	for &slot in av.cache {
		if slot.state != .Empty && slot.url == url {
			slot.last_used = av.frame
			if slot.state == .Ready {
				did := slot.dagda_id
				sync.mutex_unlock(&app.att_mu)
				return did
			}
			if slot.state == .Failed && now - slot.failed_at >= AVATAR_RETRY_SECS {
				did := avatar_start_fetch_locked(app, &slot)
				sync.mutex_unlock(&app.att_mu)
				enqueue_job(app, {kind = .Fetch_Avatar, str1 = url, num = i64(did)})
			} else {
				sync.mutex_unlock(&app.att_mu)
			}
			return 0
		}
	}

	// Take an empty slot, else the least recently drawn one that isn't on screen
	// this frame and isn't loading. Never evict a face drawn this frame, so a busy
	// screen degrades to initials instead of refetching in a loop.
	chosen := -1
	for i in 0 ..< MAX_AVATAR_IMAGES {
		if av.cache[i].state == .Empty {
			chosen = i
			break
		}
	}
	if chosen < 0 {
		best := max(u64)
		for i in 0 ..< MAX_AVATAR_IMAGES {
			s := av.cache[i]
			if s.state != .Loading && s.last_used < av.frame && s.last_used < best {
				best = s.last_used
				chosen = i
			}
		}
	}
	if chosen < 0 {
		sync.mutex_unlock(&app.att_mu)
		return 0
	}

	slot := &av.cache[chosen]
	delete(slot.url)
	delete(slot.bytes)
	slot^ = {url = strings.clone(url), last_used = av.frame}
	app.dagda_images[AVATAR_IMG_SLOT_BASE + chosen] = {}
	did := avatar_start_fetch_locked(app, slot)
	sync.mutex_unlock(&app.att_mu)

	enqueue_job(app, {kind = .Fetch_Avatar, str1 = url, num = i64(did)})
	return 0
}

@(private = "file")
avatar_start_fetch_locked :: proc(app: ^Desktop_App, slot: ^Cached_Avatar) -> u64 {
	if app.next_image_id < 100 {
		app.next_image_id = 100
	}
	app.next_image_id += 1
	delete(slot.bytes)
	slot.bytes = nil
	slot.state = .Loading
	slot.dagda_id = app.next_image_id
	return slot.dagda_id
}

// Worker thread: downloads one picture into the slot reserved for dagda_id.
// Server paths go through the API client (bearer token); absolute URLs (Slack
// import) are public and are fetched without our credentials.
avatar_fetch_worker :: proc(app: ^Desktop_App, url: string, dagda_id: u64) {
	data: []u8
	err: string
	if strings.has_prefix(url, "/") {
		data, err = client.api_download_bytes(&app.api, url, allocator = context.allocator, max_bytes = MAX_AVATAR_FILE_BYTES + 1024)
	} else if strings.has_prefix(url, "https://") || strings.has_prefix(url, "http://") {
		resp := httpclient.get(url, nil, 20, context.temp_allocator, MAX_AVATAR_FILE_BYTES + 1024)
		if resp.err != "" || resp.status < 200 || resp.status >= 300 || len(resp.body) == 0 {
			err = "download failed"
		} else {
			data = make([]u8, len(resp.body))
			copy(data, transmute([]u8)resp.body)
		}
	} else {
		err = "unsupported avatar url"
	}

	format, _, ok := avatar_sniff_format(data)
	ok = ok && err == ""

	adopted := false
	sync.mutex_lock(&app.att_mu)
	for &slot in app.avatars.cache {
		if slot.dagda_id == dagda_id && slot.state == .Loading {
			if ok {
				slot.bytes = data
				slot.format = format
				slot.state = .Ready
				adopted = true
			} else {
				slot.state = .Failed
				slot.failed_at = protocol.now_unix()
			}
			break
		}
	}
	sync.mutex_unlock(&app.att_mu)
	if !adopted && len(data) > 0 {
		delete(data)
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

// Host thread, from on_image_decoded: a picture whose bytes Dagda couldn't decode
// falls back to initials. Caller holds app.att_mu.
avatar_mark_decoded_locked :: proc(app: ^Desktop_App, id: u64, ok: bool) -> bool {
	for &slot in app.avatars.cache {
		if slot.dagda_id == id {
			if !ok {
				slot.state = .Failed
				slot.failed_at = protocol.now_unix()
			}
			return true
		}
	}
	return false
}

destroy_avatar_state :: proc(app: ^Desktop_App) {
	sync.mutex_lock(&app.att_mu)
	for &slot in app.avatars.cache {
		delete(slot.url)
		delete(slot.bytes)
		slot = {}
	}
	sync.mutex_unlock(&app.att_mu)
}

// Emits the picture as an .Image element (Cover, clipped to radius) when it has
// loaded. Returns false, emitting nothing, otherwise.
add_avatar_image :: proc(app: ^Desktop_App, c: ^Builder_Cursor, id: dagda.Object_Id, role: string, bounds: dagda.Rect, radius: f32, url: string) -> bool {
	did := avatar_image_id(app, url)
	if did == 0 {
		return false
	}
	add_el(app, c, {info = {id = id, role = role}, kind = .Image, bounds = bounds})
	if c.gr_n < MAX_GRAPHICS {
		app.graphics[c.gr_n] = {
			id            = id,
			image_id      = did,
			image_fit     = .Cover,
			corner_radius = radius,
		}
		c.gr_n += 1
	}
	return true
}

// Draws the picture if it has loaded, otherwise the coloured background the
// initials sit on, under the same id. Returns true when it drew the picture, in
// which case the caller should leave the initials label empty.
add_avatar_or_rect :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	id: dagda.Object_Id,
	role: string,
	bounds: dagda.Rect,
	fill: dagda.Color,
	radius: f32,
	url: string,
) -> bool {
	if add_avatar_image(app, c, id, role, bounds, radius, url) {
		return true
	}
	add_rect(app, c, id, role, bounds, fill, radius = radius)
	return false
}

// --- Change / remove your own picture -------------------------------------

open_avatar_file_dialog :: proc(app: ^Desktop_App) -> bool {
	if app.avatars.uploading {
		return true
	}
	ok := sdlhost.show_open_dialog(
		{
			title      = "Choose a Profile Photo",
			filters    = AVATAR_FILE_FILTERS[:],
			allow_many = false,
		},
		on_avatar_file_picked,
		app,
	)
	if !ok {
		set_status_banner(app, "Could not open image picker")
	}
	return true
}

on_avatar_file_picked :: proc(ud: rawptr, res: sdlhost.File_Dialog_Result) -> bool {
	app := (^Desktop_App)(ud)
	if res.status == .Error {
		set_status_banner(app, "Image picker failed")
		return true
	}
	if res.status != .Ok || len(res.paths) == 0 || res.paths[0] == "" {
		return false
	}
	app.avatars.uploading = true
	enqueue_job(app, {kind = .Upload_Avatar, str1 = res.paths[0]})
	set_status_banner(app, "Uploading %s…", filepath.base(res.paths[0]))
	return true
}

remove_my_avatar :: proc(app: ^Desktop_App) -> bool {
	if app.avatars.uploading {
		return true
	}
	app.avatars.uploading = true
	enqueue_job(app, {kind = .Remove_Avatar})
	return true
}

// Checks a picked file before upload. Returns the MIME type, or a reason in plain words.
validate_avatar_file :: proc(data: []u8) -> (mime: string, err: string) {
	if len(data) == 0 {
		return "", "That file is empty"
	}
	if len(data) > MAX_AVATAR_FILE_BYTES {
		return "", "Profile photos must be 2 MB or smaller"
	}
	_, m, ok := avatar_sniff_format(data)
	if !ok {
		return "", "Profile photos must be PNG, JPEG, WebP or GIF"
	}
	return m, ""
}

worker_upload_avatar :: proc(app: ^Desktop_App, path: string) {
	defer {
		app.avatars.uploading = false
		_ = sdlhost.request_rebuild(app.rebuild_handle)
	}
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {
		set_status_banner(app, "Could not read %s", filepath.base(path))
		return
	}
	defer delete(data)
	mime, verr := validate_avatar_file(data)
	if verr != "" {
		set_status_banner(app, "%s", verr)
		return
	}
	actor, err := client.api_set_my_avatar(&app.api, app.api.workspace_id, data, mime)
	if err != "" {
		set_status_banner(app, "Could not change photo: %s", err)
		return
	}
	sync.mutex_lock(&app.client_state.mu)
	client.state_upsert_actor_locked(&app.client_state, actor)
	sync.mutex_unlock(&app.client_state.mu)
	set_status_banner(app, "Profile photo updated")
}

worker_remove_avatar :: proc(app: ^Desktop_App) {
	defer {
		app.avatars.uploading = false
		_ = sdlhost.request_rebuild(app.rebuild_handle)
	}
	actor, err := client.api_remove_my_avatar(&app.api, app.api.workspace_id)
	if err != "" {
		set_status_banner(app, "Could not remove photo: %s", err)
		return
	}
	sync.mutex_lock(&app.client_state.mu)
	client.state_upsert_actor_locked(&app.client_state, actor)
	sync.mutex_unlock(&app.client_state.mu)
	set_status_banner(app, "Profile photo removed")
}

handle_avatar_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	switch id {
	case ID_PHOTO_CHANGE_BTN, ID_PHOTO_PREVIEW:
		return open_avatar_file_dialog(app)
	case ID_PHOTO_REMOVE_BTN:
		return remove_my_avatar(app)
	}
	return false
}

// "Profile photo" card at the top of the Status panel. Returns its height.
build_photo_card :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w: f32) -> f32 {
	t := app.theme
	cpad: f32 = 12
	h := PHOTO_CARD_H
	add_rect(app, c, ID_PHOTO_CARD, "status.photo_card", {x, y, w, h}, t.bg_card, t.border, 1, 9)

	sync.mutex_lock(&app.client_state.mu)
	me := app.client_state.me
	me_name := strings.clone(me.display_name if me.display_name != "" else me.handle, context.temp_allocator)
	me_url := strings.clone(me.avatar_url, context.temp_allocator)
	sync.mutex_unlock(&app.client_state.mu)

	av_sz: f32 = 52
	av := dagda.Rect{x + cpad, y + (h - av_sz) / 2, av_sz, av_sz}
	photo := add_avatar_or_rect(app, c, ID_PHOTO_PREVIEW, "status.photo_preview", av, avatar_color_for_name(me_name), av_sz / 2, me_url)
	init_buf: [8]u8
	init_s := "" if photo else format_initials(init_buf[:], me_name)
	add_label(app, c, ID_PHOTO_PREVIEW_TXT, "status.photo_initials", strings.clone(init_s, context.temp_allocator), {av.x, av.y - 1, av_sz, av_sz}, {
		box = .None, color = {255, 255, 255, 255}, font_size = 18, align = .Center, valign = .Middle, inset = 0,
	})

	bx := av.x + av_sz + 12
	bw := x + w - cpad - bx
	add_label(app, c, ID_PHOTO_TITLE, "status.photo_title", "Profile Photo", {bx, y + 10, bw, 20}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
	})
	busy := app.avatars.uploading
	has_photo := me_url != ""
	change_lbl := "Working…" if busy else ("Change photo…" if has_photo else "Upload photo…")
	remove_w: f32 = has_photo ? 84 : 0
	change_w := bw - (remove_w + 6 if has_photo else 0)
	add_button(app, c, ID_PHOTO_CHANGE_BTN, "status.photo_change", change_lbl, {bx, y + 36, change_w, 30}, {
		fill          = t.bg_surface,
		hover         = t.bg_hover,
		border        = t.border,
		text          = t.text_primary,
		corner_radius = 7,
		font_size     = 12,
	})
	if has_photo {
		add_button(app, c, ID_PHOTO_REMOVE_BTN, "status.photo_remove", "Remove", {bx + change_w + 6, y + 36, remove_w, 30}, {
			fill          = t.bg_surface,
			hover         = t.bg_hover,
			border        = t.border,
			text          = t.danger,
			corner_radius = 7,
			font_size     = 12,
		})
	}
	return h
}
