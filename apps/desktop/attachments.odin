package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

ATT_IMG_MAX_W :: f32(320)
ATT_IMG_MAX_H :: f32(200)
ATT_IMG_DEF_W :: f32(260)
ATT_IMG_DEF_H :: f32(156)
ATT_CHIP_H    :: f32(32)
ATT_GAP       :: f32(6)

ATT_MAX_UPLOAD_BYTES :: 50 * 1024 * 1024

Image_Source_Format :: type_of(sdlhost.Image_Source{}.format)

Pending_Attachment :: struct {
	id:         string,
	channel_id: string,
	filename:   string,
	mime_type:  string,
	byte_size:  i64,
}

Image_Fetch_State :: enum {
	Empty,
	Loading,
	Ready,
	Failed,
}

Cached_Att_Image :: struct {
	state:     Image_Fetch_State,
	att_id:    string,
	dagda_id:  u64,
	format:    Image_Source_Format,
	bytes:     []u8,
	nat_w:     i32,
	nat_h:     i32,
	last_used: u64,
}

Att_Click_Target :: struct {
	btn_id:       dagda.Object_Id,
	att_id:       string,
	download_url: string,
}

@(private = "file")
UPLOAD_FILE_FILTERS := [?]sdlhost.File_Dialog_Filter{
	{name = "All Files", pattern = "*"},
	{name = "Images", pattern = "png;jpg;jpeg;webp;gif"},
	{name = "Documents", pattern = "pdf;txt;md;json"},
}

mime_type_from_filename :: proc(filename: string) -> string {
	ext := strings.to_lower(filepath.ext(filename), context.temp_allocator)
	switch ext {
	case ".png":          return "image/png"
	case ".jpg", ".jpeg": return "image/jpeg"
	case ".webp":         return "image/webp"
	case ".gif":          return "image/gif"
	case ".pdf":          return "application/pdf"
	case ".txt":          return "text/plain"
	case ".md":           return "text/markdown"
	case ".json":         return "application/json"
	}
	return "application/octet-stream"
}

is_image_mime :: proc(mime: string) -> bool {
	low := strings.to_lower(strings.trim_space(mime), context.temp_allocator)
	switch low {
	case "image/png", "image/jpeg", "image/jpg", "image/webp", "image/gif":
		return true
	}
	return false
}

@(private = "file")
image_format_from_mime :: proc(mime: string) -> (Image_Source_Format, bool) {
	low := strings.to_lower(strings.trim_space(mime), context.temp_allocator)
	switch low {
	case "image/png":               return .PNG, true
	case "image/jpeg", "image/jpg": return .JPEG, true
	case "image/webp":              return .WebP, true
	case "image/gif":               return .GIF, true
	}
	return .PNG, false
}

// Inspects magic bytes first so mislabeled extensions (e.g. PNG served as .jpg)
// still pass Dagda's image decoder check.
@(private = "file")
detect_image_format :: proc(data: []u8, mime: string) -> (Image_Source_Format, bool) {
	if len(data) >= 8 &&
	   data[0] == 0x89 && data[1] == 'P' && data[2] == 'N' && data[3] == 'G' &&
	   data[4] == 0x0D && data[5] == 0x0A && data[6] == 0x1A && data[7] == 0x0A {
		return .PNG, true
	}
	if len(data) >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF {
		return .JPEG, true
	}
	if len(data) >= 6 &&
	   data[0] == 'G' && data[1] == 'I' && data[2] == 'F' && data[3] == '8' &&
	   (data[4] == '7' || data[4] == '9') && data[5] == 'a' {
		return .GIF, true
	}
	if len(data) >= 12 &&
	   data[0] == 'R' && data[1] == 'I' && data[2] == 'F' && data[3] == 'F' &&
	   data[8] == 'W' && data[9] == 'E' && data[10] == 'B' && data[11] == 'P' {
		return .WebP, true
	}
	return image_format_from_mime(mime)
}

// Lightweight bounds-checked image header parser for PNG, GIF, JPEG, and WebP.
peek_image_dimensions :: proc(data: []u8) -> (w: i32, h: i32, ok: bool) {
	// PNG IHDR
	if len(data) >= 24 &&
	   data[0] == 0x89 && data[1] == 'P' && data[2] == 'N' && data[3] == 'G' &&
	   data[12] == 'I' && data[13] == 'H' && data[14] == 'D' && data[15] == 'R' {
		pw := (u32(data[16]) << 24) | (u32(data[17]) << 16) | (u32(data[18]) << 8) | u32(data[19])
		ph := (u32(data[20]) << 24) | (u32(data[21]) << 16) | (u32(data[22]) << 8) | u32(data[23])
		if pw > 0 && ph > 0 && pw <= 16384 && ph <= 16384 {
			return i32(pw), i32(ph), true
		}
		return 0, 0, false
	}

	// GIF87a / GIF89a
	if len(data) >= 10 &&
	   data[0] == 'G' && data[1] == 'I' && data[2] == 'F' && data[3] == '8' {
		pw := u32(data[6]) | (u32(data[7]) << 8)
		ph := u32(data[8]) | (u32(data[9]) << 8)
		if pw > 0 && ph > 0 {
			return i32(pw), i32(ph), true
		}
		return 0, 0, false
	}

	// WebP (VP8X / VP8L / VP8 )
	if len(data) >= 30 &&
	   data[0] == 'R' && data[1] == 'I' && data[2] == 'F' && data[3] == 'F' &&
	   data[8] == 'W' && data[9] == 'E' && data[10] == 'B' && data[11] == 'P' {
		tag := string(data[12:16])
		if tag == "VP8X" {
			pw := 1 + (u32(data[24]) | (u32(data[25]) << 8) | (u32(data[26]) << 16))
			ph := 1 + (u32(data[27]) | (u32(data[28]) << 8) | (u32(data[29]) << 16))
			if pw > 0 && ph > 0 && pw <= 16384 && ph <= 16384 {
				return i32(pw), i32(ph), true
			}
		} else if tag == "VP8L" && data[20] == 0x2F {
			bits := u32(data[21]) | (u32(data[22]) << 8) | (u32(data[23]) << 16) | (u32(data[24]) << 24)
			pw := 1 + (bits & 0x3FFF)
			ph := 1 + ((bits >> 14) & 0x3FFF)
			if pw > 0 && ph > 0 {
				return i32(pw), i32(ph), true
			}
		} else if tag == "VP8 " && data[23] == 0x9D && data[24] == 0x01 && data[25] == 0x2A {
			pw := (u32(data[26]) | (u32(data[27]) << 8)) & 0x3FFF
			ph := (u32(data[28]) | (u32(data[29]) << 8)) & 0x3FFF
			if pw > 0 && ph > 0 {
				return i32(pw), i32(ph), true
			}
		}
		return 0, 0, false
	}

	// JPEG SOF marker scan
	if len(data) >= 4 && data[0] == 0xFF && data[1] == 0xD8 {
		i := 2
		for i + 4 < len(data) {
			if data[i] != 0xFF {
				break
			}
			for i < len(data) && data[i] == 0xFF {
				i += 1
			}
			if i >= len(data) {
				break
			}
			marker := data[i]
			i += 1
			if marker == 0xD9 || marker == 0xDA {
				break
			}
			if marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7) {
				continue
			}
			if i + 2 > len(data) {
				break
			}
			seg_len := int(u16(data[i]) << 8 | u16(data[i + 1]))
			if seg_len < 2 || i + seg_len > len(data) {
				break
			}
			is_sof :=
				(marker >= 0xC0 && marker <= 0xC3) ||
				(marker >= 0xC5 && marker <= 0xC7) ||
				(marker >= 0xC9 && marker <= 0xCB) ||
				(marker >= 0xCD && marker <= 0xCF)
			if is_sof && seg_len >= 7 {
				ph := i32(u16(data[i + 3]) << 8 | u16(data[i + 4]))
				pw := i32(u16(data[i + 5]) << 8 | u16(data[i + 6]))
				if pw > 0 && ph > 0 {
					return pw, ph, true
				}
				return 0, 0, false
			}
			i += seg_len
		}
	}
	return 0, 0, false
}

format_byte_size :: proc(buf: []u8, byte_size: i64) -> string {
	if byte_size < 0 {
		return "0 B"
	}
	if byte_size < 1024 {
		return fmt.bprintf(buf, "%d B", byte_size)
	}
	kb := f64(byte_size) / 1024.0
	if kb < 1024.0 {
		return fmt.bprintf(buf, "%.1f KB", kb)
	}
	mb := kb / 1024.0
	return fmt.bprintf(buf, "%.1f MB", mb)
}

@(private = "file")
free_pending_attachment :: proc(p: ^Pending_Attachment) {
	delete(p.id)
	delete(p.channel_id)
	delete(p.filename)
	delete(p.mime_type)
	p^ = {}
}

pending_attachments_count_for_channel :: proc(app: ^Desktop_App, cid: string) -> int {
	if cid == "" {
		return 0
	}
	sync.mutex_lock(&app.att_mu)
	defer sync.mutex_unlock(&app.att_mu)
	n := 0
	for p in app.pending_attachments {
		if p.channel_id == cid {
			n += 1
		}
	}
	return n
}

take_pending_attachment_ids :: proc(app: ^Desktop_App, cid: string) -> (ids: [MAX_PENDING_ATTACHMENTS]string, count: int) {
	if cid == "" {
		return {}, 0
	}
	sync.mutex_lock(&app.att_mu)
	defer sync.mutex_unlock(&app.att_mu)
	for i := 0; i < len(app.pending_attachments); {
		if app.pending_attachments[i].channel_id == cid && count < MAX_PENDING_ATTACHMENTS {
			ids[count] = strings.clone(app.pending_attachments[i].id, context.temp_allocator)
			count += 1
			free_pending_attachment(&app.pending_attachments[i])
			ordered_remove(&app.pending_attachments, i)
		} else {
			i += 1
		}
	}
	return ids, count
}

remove_pending_attachment_at :: proc(app: ^Desktop_App, cid: string, visible_idx: int) -> bool {
	if cid == "" || visible_idx < 0 {
		return false
	}
	sync.mutex_lock(&app.att_mu)
	defer sync.mutex_unlock(&app.att_mu)
	seen := 0
	for i := 0; i < len(app.pending_attachments); i += 1 {
		if app.pending_attachments[i].channel_id == cid {
			if seen == visible_idx {
				free_pending_attachment(&app.pending_attachments[i])
				ordered_remove(&app.pending_attachments, i)
				return true
			}
			seen += 1
		}
	}
	return false
}

clear_all_pending_attachments :: proc(app: ^Desktop_App) {
	sync.mutex_lock(&app.att_mu)
	defer sync.mutex_unlock(&app.att_mu)
	for &p in app.pending_attachments {
		free_pending_attachment(&p)
	}
	clear(&app.pending_attachments)
}

destroy_attachment_state :: proc(app: ^Desktop_App) {
	clear_all_pending_attachments(app)
	delete(app.pending_attachments)
	sync.mutex_lock(&app.att_mu)
	for &slot in app.image_cache {
		delete(slot.att_id)
		delete(slot.bytes)
		slot = {}
	}
	sync.mutex_unlock(&app.att_mu)
	destroy_avatar_state(app)
}

// Opens the native OS Open File dialog on the host thread (Ctrl/Cmd+U or "+" button).
open_upload_file_dialog :: proc(app: ^Desktop_App) -> bool {
	sync.mutex_lock(&app.job_mu)
	signed := app.signed_in
	sync.mutex_unlock(&app.job_mu)
	if !signed {
		return false
	}
	sync.mutex_lock(&app.client_state.mu)
	cid := strings.clone(app.client_state.active_channel_id, context.temp_allocator)
	sync.mutex_unlock(&app.client_state.mu)
	if cid == "" {
		return false
	}
	if pending_attachments_count_for_channel(app, cid) >= MAX_PENDING_ATTACHMENTS {
		set_status_banner(app, "Maximum %d attachments per message", MAX_PENDING_ATTACHMENTS)
		return true
	}
	ok := sdlhost.show_open_dialog(
		{
			title      = "Attach File",
			filters    = UPLOAD_FILE_FILTERS[:],
			allow_many = true,
		},
		on_file_dialog_result,
		app,
	)
	if !ok {
		set_status_banner(app, "Could not open file picker")
		return true
	}
	return false
}

on_file_dialog_result :: proc(ud: rawptr, res: sdlhost.File_Dialog_Result) -> bool {
	app := (^Desktop_App)(ud)
	if res.status == .Error {
		if res.error_message != "" {
			set_status_banner(app, "File picker failed: %s", res.error_message)
		} else {
			set_status_banner(app, "File picker failed")
		}
		return true
	}
	if res.status != .Ok || len(res.paths) == 0 {
		return false
	}
	sync.mutex_lock(&app.client_state.mu)
	cid := strings.clone(app.client_state.active_channel_id, context.temp_allocator)
	sync.mutex_unlock(&app.client_state.mu)
	if cid == "" {
		return false
	}
	cur := pending_attachments_count_for_channel(app, cid)
	room := MAX_PENDING_ATTACHMENTS - cur
	if room <= 0 {
		set_status_banner(app, "Maximum %d attachments per message", MAX_PENDING_ATTACHMENTS)
		return true
	}
	queued := 0
	for p in res.paths {
		if queued >= room {
			break
		}
		if p == "" {
			continue
		}
		enqueue_job(app, {kind = .Upload_File, str1 = cid, str2 = p})
		queued += 1
	}
	if queued > 0 {
		set_status_banner(app, "Uploading %d file%s…", queued, queued == 1 ? "" : "s")
		return true
	}
	return false
}

// Worker-thread file read + MIME detection + upload via client.api_upload_bytes.
att_upload_file_worker :: proc(app: ^Desktop_App, channel_id, path: string) {
	if channel_id == "" || path == "" {
		return
	}
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil {
		set_status_banner(app, "Could not read file: %s", filepath.base(path))
		_ = sdlhost.request_rebuild(app.rebuild_handle)
		return
	}
	if len(data) == 0 {
		set_status_banner(app, "Cannot upload empty file: %s", filepath.base(path))
		_ = sdlhost.request_rebuild(app.rebuild_handle)
		return
	}
	if len(data) > ATT_MAX_UPLOAD_BYTES {
		set_status_banner(app, "File exceeds 50 MB limit: %s", filepath.base(path))
		_ = sdlhost.request_rebuild(app.rebuild_handle)
		return
	}

	filename := filepath.base(path)
	if filename == "" {
		filename = "attachment"
	}
	mime := mime_type_from_filename(filename)
	w, h: i32
	if is_image_mime(mime) {
		pw, ph, ok := peek_image_dimensions(data)
		if ok {
			w, h = pw, ph
		}
	}

	res, err := client.api_upload_bytes(
		&app.api,
		channel_id,
		filename,
		mime,
		data,
		width = w,
		height = h,
		allocator = context.temp_allocator,
	)
	if err != "" {
		set_status_banner(app, "Upload failed: %s", err)
		_ = sdlhost.request_rebuild(app.rebuild_handle)
		return
	}

	sync.mutex_lock(&app.att_mu)
	cur := 0
	for p in app.pending_attachments {
		if p.channel_id == channel_id {
			cur += 1
		}
	}
	if cur < MAX_PENDING_ATTACHMENTS {
		append(
			&app.pending_attachments,
			Pending_Attachment{
				id         = strings.clone(res.attachment.id),
				channel_id = strings.clone(channel_id),
				filename   = strings.clone(res.attachment.filename != "" ? res.attachment.filename : filename),
				mime_type  = strings.clone(res.attachment.mime_type != "" ? res.attachment.mime_type : mime),
				byte_size  = res.attachment.byte_size > 0 ? res.attachment.byte_size : i64(len(data)),
			},
		)
	}
	sync.mutex_unlock(&app.att_mu)

	set_status_banner(app, "Attached %s", filename)
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

// Worker-thread async download of an image attachment into its reserved cache slot.
att_fetch_image_worker :: proc(app: ^Desktop_App, att_id, download_url, mime_type: string, dagda_id: u64) {
	url := download_url
	if url == "" && att_id != "" {
		if res, err := client.api_get_attachment(&app.api, att_id, context.temp_allocator); err == "" {
			url = res.download_url != "" ? res.download_url : res.attachment.download_url
		}
	}

	raw_bytes: []u8
	err: string
	if url != "" {
		raw_bytes, err = client.api_download_bytes(&app.api, url, allocator = context.allocator, max_bytes = 8 * 1024 * 1024)
	} else {
		err = "missing download url"
	}

	img_fmt, fmt_ok := detect_image_format(raw_bytes, mime_type)
	pw, ph, dim_ok := peek_image_dimensions(raw_bytes)
	ok := err == "" && len(raw_bytes) > 0 && fmt_ok

	adopted := false
	sync.mutex_lock(&app.att_mu)
	for &slot in app.image_cache {
		if slot.dagda_id == dagda_id && slot.state == .Loading {
			if ok {
				slot.bytes = raw_bytes
				slot.format = img_fmt
				if dim_ok && pw > 0 && ph > 0 {
					if slot.nat_w != pw || slot.nat_h != ph {
						slot.nat_w = pw
						slot.nat_h = ph
						app.att_heights_dirty = true
					}
				}
				slot.state = .Ready
				adopted = true
			} else {
				slot.state = .Failed
				app.att_heights_dirty = true
			}
			break
		}
	}
	sync.mutex_unlock(&app.att_mu)

	if !adopted && len(raw_bytes) > 0 {
		delete(raw_bytes)
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

att_open_attachment_worker :: proc(app: ^Desktop_App, att_id: string) {
	if att_id == "" {
		return
	}
	res, err := client.api_get_attachment(&app.api, att_id, context.temp_allocator)
	if err != "" {
		set_status_banner(app, "Could not open attachment: %s", err)
		_ = sdlhost.request_rebuild(app.rebuild_handle)
		return
	}
	url := res.download_url != "" ? res.download_url : res.attachment.download_url
	if url != "" {
		open_external_url(url)
	}
}

// Host-thread callback invoked by Dagda when an async Image_Source finishes decoding.
on_image_decoded :: proc(ud: rawptr, id: u64, width, height: int, ok: bool) {
	app := (^Desktop_App)(ud)
	sync.mutex_lock(&app.att_mu)
	defer sync.mutex_unlock(&app.att_mu)
	if avatar_mark_decoded_locked(app, id, ok) {
		return
	}
	for &slot in app.image_cache {
		if slot.dagda_id == id {
			if ok && width > 0 && height > 0 {
				if slot.nat_w <= 0 || slot.nat_h <= 0 {
					slot.nat_w = i32(width)
					slot.nat_h = i32(height)
					app.att_heights_dirty = true
				}
			} else if !ok {
				slot.state = .Failed
				app.att_heights_dirty = true
			}
			break
		}
	}
}

// Host-thread sync of App.images borrowed table & deferred virtual-list remeasure.
att_sync_dagda_images :: proc(app: ^Desktop_App) {
	dirty := false
	sync.mutex_lock(&app.att_mu)
	for i in 0 ..< MAX_CACHED_IMAGES {
		slot := app.image_cache[i]
		if slot.state == .Ready && slot.dagda_id != 0 && len(slot.bytes) > 0 {
			app.dagda_images[i] = {
				id          = slot.dagda_id,
				format      = slot.format,
				bytes       = slot.bytes,
				sampling    = .Smooth,
				async       = true,
				placeholder = app.theme.bg_surface,
				max_width   = 640,
				max_height  = 400,
			}
		} else {
			app.dagda_images[i] = {}
		}
	}
	dirty = app.att_heights_dirty
	app.att_heights_dirty = false
	sync.mutex_unlock(&app.att_mu)

	if dirty {
		// #43/#44 Sidebar & Polish: targeted row invalidation in sync_timeline_scroll_stability
		// preserves scroll anchor stability when attachment dimensions finish loading.
		app.side.att_dirty_for_scroll = true
	}
}

// Host-thread lookup / LRU reservation for a visible image attachment.
@(private = "file")
att_cache_get_or_request :: proc(app: ^Desktop_App, att: protocol.Attachment) -> (state: Image_Fetch_State, dagda_id: u64) {
	if att.id == "" {
		return .Failed, 0
	}
	sync.mutex_lock(&app.att_mu)
	app.image_lru_clock += 1
	tick := app.image_lru_clock

	for &slot in app.image_cache {
		if slot.state != .Empty && slot.att_id == att.id {
			slot.last_used = tick
			st := slot.state
			did := slot.dagda_id
			sync.mutex_unlock(&app.att_mu)
			return st, did
		}
	}

	// Pick an empty slot or evict the least-recently-used slot.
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

	// Clear any previous entry on the host thread (Dagda prunes old textures after build_canvas).
	old := &app.image_cache[chosen]
	delete(old.att_id)
	delete(old.bytes)
	app.dagda_images[chosen] = {}

	if app.next_image_id < 100 {
		app.next_image_id = 100
	}
	app.next_image_id += 1
	new_id := app.next_image_id

	fmt_guess, _ := image_format_from_mime(att.mime_type)
	app.image_cache[chosen] = {
		state     = .Loading,
		att_id    = strings.clone(att.id),
		dagda_id  = new_id,
		format    = fmt_guess,
		nat_w     = att.width,
		nat_h     = att.height,
		last_used = tick,
	}
	sync.mutex_unlock(&app.att_mu)

	enqueue_job(app, {
		kind = .Fetch_Image,
		str1 = att.id,
		str2 = att.download_url,
		str3 = att.mime_type,
		num  = i64(new_id),
	})
	return .Loading, new_id
}

// Computes exact preview box dimensions (w, h) for an attachment, shared by
// vlist_measure_row and build_canvas so virtualized rows never clip or overlap.
att_preview_size :: proc(app: ^Desktop_App, att: protocol.Attachment, max_w: f32) -> (w: f32, h: f32) {
	// Preferences Modal: honor "Show inline image previews"
	if !prefs_show_image_previews(app) || !is_image_mime(att.mime_type) {
		return min(max_w, 340), ATT_CHIP_H
	}

	nw := att.width
	nh := att.height
	failed := false
	sync.mutex_lock(&app.att_mu)
	for slot in app.image_cache {
		if slot.state != .Empty && slot.att_id == att.id {
			if slot.state == .Failed {
				failed = true
			}
			if slot.nat_w > 0 && slot.nat_h > 0 {
				nw = slot.nat_w
				nh = slot.nat_h
			}
			break
		}
	}
	sync.mutex_unlock(&app.att_mu)

	if failed {
		return min(max_w, 340), ATT_CHIP_H
	}

	box_max_w := min(max(max_w, 80), ATT_IMG_MAX_W)
	box_max_h := ATT_IMG_MAX_H
	if nw > 0 && nh > 0 {
		fw := f32(nw)
		fh := f32(nh)
		scale := min(f32(1.0), min(box_max_w / fw, box_max_h / fh))
		pw := math.round(fw * scale)
		ph := math.round(fh * scale)
		return clamp(pw, 64, box_max_w), clamp(ph, 48, box_max_h)
	}
	return min(box_max_w, ATT_IMG_DEF_W), ATT_IMG_DEF_H
}

measure_attachments_height :: proc(app: ^Desktop_App, atts: []protocol.Attachment, content_w: f32) -> f32 {
	if len(atts) == 0 {
		return 0
	}
	count := min(len(atts), MAX_MSG_ATTACHMENTS_PER_ROW)
	total: f32 = 0
	for a in 0 ..< count {
		_, ah := att_preview_size(app, atts[a], content_w)
		total += ATT_GAP + ah
	}
	return total + 4
}

// Emits inline image previews (smooth-scaled, rounded) and clickable file chips
// for up to MAX_MSG_ATTACHMENTS_PER_ROW attachments in a visible message row.
build_message_attachments :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	child_n: ^int,
	vis_row_idx: int,
	atts: []protocol.Attachment,
	content_x, start_y, content_w: f32,
) -> f32 {
	if len(atts) == 0 {
		return start_y
	}
	t := app.theme
	cur_y := start_y
	count := min(len(atts), MAX_MSG_ATTACHMENTS_PER_ROW)

	for a in 0 ..< count {
		att := atts[a]
		cur_y += ATT_GAP
		slot_base := ID_MSG_ATT_BASE + dagda.Object_Id(vis_row_idx * (MAX_MSG_ATTACHMENTS_PER_ROW * 2) + a * 2)
		img_el_id := slot_base + 0
		btn_el_id := slot_base + 1
		chip_slot := vis_row_idx * MAX_MSG_ATTACHMENTS_PER_ROW + a

		pw, ph := att_preview_size(app, att, content_w)

		// Preferences Modal: honor "Show inline image previews"
		if prefs_show_image_previews(app) && is_image_mime(att.mime_type) {
			st, dagda_id := att_cache_get_or_request(app, att)
			if st == .Ready && dagda_id != 0 {
				// Crisp smooth-scaled rounded image preview via Dagda v0.18 .Image element.
				add_el(app, c, {info = {id = img_el_id, role = "message.image"}, kind = .Image, bounds = {content_x, cur_y, pw, ph}})
				if c.gr_n < MAX_GRAPHICS {
					app.graphics[c.gr_n] = {
						id            = img_el_id,
						image_id      = dagda_id,
						image_fit     = .Fit,
						corner_radius = 8,
					}
					c.gr_n += 1
				}
				append_scroll_child(app, child_n, img_el_id)

				// Transparent clickable overlay button with subtle rounded border & hover tint.
				add_button(app, c, btn_el_id, "message.image_open", "", {content_x, cur_y, pw, ph}, {
					fill          = {0, 0, 0, 0},
					hover         = t.is_dark ? dagda.Color{255, 255, 255, 22} : dagda.Color{0, 0, 0, 16},
					border        = t.border,
					text          = {0, 0, 0, 0},
					corner_radius = 8,
					font_size     = 11,
				})
				append_scroll_child(app, child_n, btn_el_id)

				if app.att_click_count < len(app.att_click_targets) {
					app.att_click_targets[app.att_click_count] = {
						btn_id       = btn_el_id,
						att_id       = att.id,
						download_url = att.download_url,
					}
					app.att_click_count += 1
				}
				cur_y += ph
				continue
			} else if st == .Loading {
				lbl := fmt.bprintf(app.att_chip_labels[chip_slot][:], "🖼  Loading %s…", truncate_preview(att.filename, 28))
				add_button(app, c, btn_el_id, "message.image_loading", lbl, {content_x, cur_y, pw, ph}, {
					fill          = t.bg_surface,
					hover         = t.bg_hover,
					border        = t.border,
					text          = t.text_muted,
					corner_radius = 8,
					font_size     = 12,
				})
				append_scroll_child(app, child_n, btn_el_id)
				if app.att_click_count < len(app.att_click_targets) {
					app.att_click_targets[app.att_click_count] = {
						btn_id       = btn_el_id,
						att_id       = att.id,
						download_url = att.download_url,
					}
					app.att_click_count += 1
				}
				cur_y += ph
				continue
			}
			// .Failed falls through to clickable file chip below.
		}

		// Non-image file chip (or failed image fallback).
		sz_tmp: [24]u8
		sz_str := format_byte_size(sz_tmp[:], att.byte_size)
		fname := att.filename != "" ? truncate_preview(att.filename, 34) : "attachment"
		lbl := fmt.bprintf(app.att_chip_labels[chip_slot][:], "📎  %s (%s)", fname, sz_str)
		chip_w := clamp(math.ceil(sdlhost.measure_text(lbl, 12).width) + 28, 140, min(content_w, 380))
		add_button(app, c, btn_el_id, "message.attachment", lbl, {content_x, cur_y, chip_w, ATT_CHIP_H}, {
			fill          = t.bg_card,
			hover         = t.bg_hover,
			border        = t.border,
			text          = t.text_primary,
			corner_radius = 8,
			font_size     = 12,
			align         = .Left,
			inset         = 10,
		})
		append_scroll_child(app, child_n, btn_el_id)
		if app.att_click_count < len(app.att_click_targets) {
			app.att_click_targets[app.att_click_count] = {
				btn_id       = btn_el_id,
				att_id       = att.id,
				download_url = att.download_url,
			}
			app.att_click_count += 1
		}
		cur_y += ATT_CHIP_H
	}
	return cur_y + 4
}

// Renders the compact pending-attachment strip directly above the composer.
build_pending_attachments_bar :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	active_cid: string,
	main_x, bar_y, main_w: f32,
) -> int {
	if active_cid == "" {
		return 0
	}
	t := app.theme

	// Snapshot active channel's pending attachment labels under lock.
	n := 0
	lbls: [MAX_PENDING_ATTACHMENTS]string
	sync.mutex_lock(&app.att_mu)
	for p in app.pending_attachments {
		if p.channel_id == active_cid && n < MAX_PENDING_ATTACHMENTS {
			lbls[n] = fmt.bprintf(app.pending_labels[n][:], "📎 %s", truncate_preview(p.filename, 20))
			n += 1
		}
	}
	sync.mutex_unlock(&app.att_mu)

	if n == 0 {
		return 0
	}

	add_rect(app, c, ID_PENDING_ATT_BAR, "composer.pending_bar", {main_x, bar_y, main_w, PENDING_BAR_H}, t.bg_surface, t.border_subtle, 1)

	cx := main_x + 16
	max_x := main_x + main_w - 16
	for k in 0 ..< n {
		lbl_full := lbls[k]
		lbl_w := clamp(math.ceil(sdlhost.measure_text(lbl_full, 12).width) + 18, 72, 190)
		rm_w: f32 = 22
		if cx + lbl_w + rm_w > max_x {
			break
		}
		lbl_id := ID_PENDING_ATT_BASE + dagda.Object_Id(k * 2 + 0)
		rm_id  := ID_PENDING_ATT_BASE + dagda.Object_Id(k * 2 + 1)

		add_label(app, c, lbl_id, "composer.pending_name", lbl_full, {cx, bar_y + 5, lbl_w, 24}, {
			box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 6,
		})
		add_button(app, c, rm_id, "composer.pending_remove", "×", {cx + lbl_w, bar_y + 5, rm_w, 24}, {
			fill = t.bg_card, hover = t.bg_hover, border = t.border, text = t.text_secondary, corner_radius = 6, font_size = 13,
		})
		cx += lbl_w + rm_w + 10
	}
	return n
}

// Handles clicks on pending-attachment remove buttons and timeline attachment previews/chips.
handle_attachment_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	// Pending attachment remove ("×") buttons: ID_PENDING_ATT_BASE + k*2 + 1
	if id >= ID_PENDING_ATT_BASE && id < ID_PENDING_ATT_BASE + dagda.Object_Id(MAX_PENDING_ATTACHMENTS * 2) {
		offset := int(id - ID_PENDING_ATT_BASE)
		if offset % 2 == 1 {
			vis_idx := offset / 2
			sync.mutex_lock(&app.client_state.mu)
			cid := strings.clone(app.client_state.active_channel_id, context.temp_allocator)
			sync.mutex_unlock(&app.client_state.mu)
			if remove_pending_attachment_at(app, cid, vis_idx) {
				set_status_banner(app, "Removed attachment")
				return true
			}
		}
	}

	// Timeline image preview & file chip clicks -> open download URL in system browser.
	for i in 0 ..< app.att_click_count {
		tgt := app.att_click_targets[i]
		if tgt.btn_id == id {
			if tgt.download_url != "" {
				open_external_url(tgt.download_url)
				set_status_banner(app, "Opened attachment in browser")
			} else if tgt.att_id != "" {
				enqueue_job(app, {kind = .Open_Attachment, str1 = tgt.att_id})
			}
			return true
		}
	}
	return false
}
