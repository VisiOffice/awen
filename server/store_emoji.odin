package server

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:protocol"

MAX_CUSTOM_EMOJI_DATA_URL_BYTES :: 128 * 1024
MAX_CUSTOM_EMOJI_UPLOAD_BYTES :: 2 * 1024 * 1024

Create_Emoji_Result :: struct {
	emoji:      protocol.Custom_Emoji `json:"emoji"`,
	upload_url: string                `json:"upload_url,omitempty"`,
}

Emoji_Removed_Payload :: struct {
	id:           string `json:"id"`,
	workspace_id: string `json:"workspace_id"`,
	shortcode:    string `json:"shortcode"`,
}

@(private)
emoji_key :: proc(workspace_id, shortcode: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s:%s", workspace_id, shortcode, allocator = allocator)
}

@(private)
is_s3_configured :: proc(s3_cfg: protocol.S3_Config) -> bool {
	return s3_cfg.endpoint != "" && s3_cfg.bucket != "" && s3_cfg.access_key != "" && s3_cfg.secret_key != ""
}

@(private)
normalize_shortcode :: proc(raw: string, allocator := context.temp_allocator) -> (shortcode: string, err_msg: string) {
	trimmed := strings.trim_space(raw)
	trimmed = strings.trim(trimmed, ":")
	lowered := strings.to_lower(trimmed, allocator)
	if len(lowered) < 2 || len(lowered) > 32 {
		return "", "invalid shortcode: must be 2-32 characters of [a-z0-9_-]"
	}
	for i := 0; i < len(lowered); i += 1 {
		c := lowered[i]
		ok := (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !ok {
			return "", "invalid shortcode: only lowercase letters, numbers, underscores, and hyphens are allowed"
		}
	}
	return lowered, ""
}

@(private)
hydrate_custom_emoji :: proc(
	ce: protocol.Custom_Emoji,
	s3_cfg: protocol.S3_Config,
	allocator := context.temp_allocator,
) -> protocol.Custom_Emoji {
	out := ce
	if ce.object_key != "" && is_s3_configured(s3_cfg) {
		out.image_url = protocol.presign_s3_url(s3_cfg, "GET", ce.object_key, 3600, allocator = allocator)
	}
	return out
}

@(private)
is_workspace_admin_or_owner_locked :: proc(s: ^Store, workspace_id: string, actor: protocol.Actor) -> bool {
	if actor.user_id != "" {
		wk := fmt.tprintf("%s:%s", workspace_id, actor.user_id)
		if wm, ok := s.workspace_members[wk]; ok && wm.revoked_at == 0 {
			if wm.role == "owner" || wm.role == "admin" {
				return true
			}
		}
	}
	for _, wm in s.workspace_members {
		if wm.workspace_id == workspace_id && wm.actor_id == actor.id && wm.revoked_at == 0 {
			if wm.role == "owner" || wm.role == "admin" {
				return true
			}
		}
	}
	// Local bootstrap mode: human actor with owner/admin role on a workspace channel (no OIDC workspace_members row).
	if actor.kind == "human" && actor.user_id == "" {
		for _, cm in s.members {
			if cm.workspace_id == workspace_id && cm.actor_id == actor.id {
				if cm.role == "owner" || cm.role == "admin" {
					return true
				}
			}
		}
	}
	return false
}

store_list_custom_emoji :: proc(
	s: ^Store,
	actor: protocol.Actor,
	workspace_id: string,
	s3_cfg := protocol.S3_Config{},
	allocator := context.temp_allocator,
) -> (
	items: []protocol.Custom_Emoji,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if actor.workspace_id != workspace_id {
		return nil, "forbidden"
	}

	out := make([dynamic]protocol.Custom_Emoji, 0, 8, allocator)
	for _, ce in s.custom_emoji {
		if ce.workspace_id != workspace_id {
			continue
		}
		append(&out, hydrate_custom_emoji(ce, s3_cfg, allocator))
	}

	slice.sort_by(out[:], proc(a, b: protocol.Custom_Emoji) -> bool {
		return a.shortcode < b.shortcode
	})
	return out[:], ""
}

store_create_custom_emoji :: proc(
	s: ^Store,
	actor: protocol.Actor,
	workspace_id: string,
	raw_shortcode: string,
	raw_image_url: string,
	raw_filename: string,
	raw_mime_type: string,
	byte_size: i64,
	s3_cfg := protocol.S3_Config{},
	allocator := context.temp_allocator,
) -> (
	res: Create_Emoji_Result,
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if actor.workspace_id != workspace_id {
		return {}, {}, "forbidden"
	}
	if _, wok := s.workspaces[workspace_id]; !wok {
		return {}, {}, "workspace not found"
	}

	shortcode, sc_err := normalize_shortcode(raw_shortcode, context.temp_allocator)
	if sc_err != "" {
		return {}, {}, sc_err
	}

	lookup_key := emoji_key(workspace_id, shortcode)
	if _, exists := s.custom_emoji[lookup_key]; exists {
		return {}, {}, "duplicate shortcode: custom emoji already exists"
	}

	url := strings.trim_space(raw_image_url)
	filename := strings.trim_space(raw_filename)
	mime_type := strings.trim_space(raw_mime_type)

	eid := protocol.new_id("emj")
	object_key := ""
	stored_image_url := ""
	upload_url := ""

	if url != "" {
		lower_url := strings.to_lower(url, context.temp_allocator)
		if strings.has_prefix(lower_url, "data:image/") {
			if strings.has_prefix(lower_url, "data:image/svg") {
				return {}, {}, "SVG data URIs are not allowed for custom emoji"
			}
			if len(url) > MAX_CUSTOM_EMOJI_DATA_URL_BYTES {
				return {}, {}, "image_url data URI exceeds 128 KB limit"
			}
			stored_image_url = strings.clone(url)
		} else if strings.has_prefix(lower_url, "https://") || strings.has_prefix(lower_url, "http://") {
			if len(url) > 2048 {
				return {}, {}, "image_url is too long"
			}
			stored_image_url = strings.clone(url)
		} else {
			return {}, {}, "image_url must be an http(s) URL or data:image/ URI"
		}
	} else if filename != "" || mime_type != "" {
		if !is_s3_configured(s3_cfg) {
			return {}, {}, "object storage is not configured; provide image_url"
		}
		if byte_size < 0 || byte_size > MAX_CUSTOM_EMOJI_UPLOAD_BYTES {
			return {}, {}, "emoji image exceeds 2 MiB limit"
		}
		if mime_type != "" {
			lower_mime := strings.to_lower(mime_type, context.temp_allocator)
			if !strings.has_prefix(lower_mime, "image/") || strings.contains(lower_mime, "svg") {
				return {}, {}, "mime_type must be a raster image type (PNG, GIF, WebP, or JPEG)"
			}
		}
		base_name := filename
		if base_name == "" {
			lower_mime := strings.to_lower(mime_type, context.temp_allocator)
			switch {
			case strings.contains(lower_mime, "gif"):
				base_name = fmt.tprintf("%s.gif", shortcode)
			case strings.contains(lower_mime, "webp"):
				base_name = fmt.tprintf("%s.webp", shortcode)
			case strings.contains(lower_mime, "jpeg") || strings.contains(lower_mime, "jpg"):
				base_name = fmt.tprintf("%s.jpg", shortcode)
			case:
				base_name = fmt.tprintf("%s.png", shortcode)
			}
		}
		safe := sanitize_filename(base_name)
		object_key = fmt.aprintf("%s/emoji/%s_%s", workspace_id, eid, safe)
		upload_url = protocol.presign_s3_url(s3_cfg, "PUT", object_key, 900, allocator = allocator)
	} else {
		return {}, {}, "image_url or filename/mime_type is required"
	}

	now := protocol.now_unix()
	ce := protocol.Custom_Emoji{
		id           = eid,
		workspace_id = strings.clone(workspace_id),
		shortcode    = strings.clone(shortcode),
		object_key   = object_key,
		image_url    = stored_image_url,
		created_by   = strings.clone(actor.id),
		created_at   = now,
	}

	owned_key := emoji_key(workspace_id, shortcode, context.allocator)
	s.custom_emoji[owned_key] = ce

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO custom_emoji (id, workspace_id, shortcode, object_key, image_url, created_by, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7)",
			{
				ce.id,
				ce.workspace_id,
				ce.shortcode,
				ce.object_key,
				ce.image_url,
				ce.created_by,
				fmt.tprintf("%d", ce.created_at),
			},
		)
	}

	hydrated := hydrate_custom_emoji(ce, s3_cfg, allocator)
	evt = append_event_locked(s, workspace_id, "", actor.id, "workspace.emoji_added", hydrated)
	return Create_Emoji_Result{emoji = hydrated, upload_url = upload_url}, evt, ""
}

store_delete_custom_emoji :: proc(
	s: ^Store,
	actor: protocol.Actor,
	workspace_id: string,
	raw_shortcode: string,
) -> (
	removed: Emoji_Removed_Payload,
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if actor.workspace_id != workspace_id {
		return {}, {}, "forbidden"
	}

	shortcode, sc_err := normalize_shortcode(raw_shortcode, context.temp_allocator)
	if sc_err != "" {
		return {}, {}, "custom emoji not found"
	}

	lookup_key := emoji_key(workspace_id, shortcode)
	ce, exists := s.custom_emoji[lookup_key]
	if !exists {
		return {}, {}, "custom emoji not found"
	}

	if ce.created_by != actor.id && !is_workspace_admin_or_owner_locked(s, workspace_id, actor) {
		return {}, {}, "forbidden: only the creator or a workspace admin/owner can delete this emoji"
	}

	delete_key(&s.custom_emoji, lookup_key)

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"DELETE FROM custom_emoji WHERE workspace_id = $1 AND shortcode = $2",
			{workspace_id, shortcode},
		)
	}

	removed = Emoji_Removed_Payload{
		id           = ce.id,
		workspace_id = ce.workspace_id,
		shortcode    = ce.shortcode,
	}
	evt = append_event_locked(s, workspace_id, "", actor.id, "workspace.emoji_removed", removed)
	return removed, evt, ""
}
