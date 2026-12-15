package cli

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

import "awen:protocol"

SLACK_IMPORT_BATCH_MAX_MESSAGES :: 250
SLACK_IMPORT_BATCH_MAX_BYTES :: 512 * 1024

@(private)
normalize_cli_handle :: proc(raw: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_left(strings.trim_space(raw), "@")
	if trimmed == "" {
		return ""
	}
	b := strings.builder_make(0, len(trimmed), allocator)
	prev_sep := false
	for i := 0; i < len(trimmed); i += 1 {
		c := trimmed[i]
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' {
			strings.write_byte(&b, c)
			prev_sep = false
		} else if c == '-' || c == '.' || c == ' ' {
			if !prev_sep && strings.builder_len(b) > 0 {
				strings.write_byte(&b, '-')
				prev_sep = true
			}
		}
	}
	return strings.trim(strings.to_string(b), "-_")
}

@(private)
unescape_slack_entities :: proc(s: string, allocator := context.temp_allocator) -> string {
	if !strings.contains_rune(s, '&') {
		return s
	}
	b := strings.builder_make(0, len(s), allocator)
	for i := 0; i < len(s); {
		if s[i] == '&' {
			if strings.has_prefix(s[i:], "&amp;") {
				strings.write_byte(&b, '&')
				i += 5
				continue
			}
			if strings.has_prefix(s[i:], "&lt;") {
				strings.write_byte(&b, '<')
				i += 4
				continue
			}
			if strings.has_prefix(s[i:], "&gt;") {
				strings.write_byte(&b, '>')
				i += 4
				continue
			}
		}
		strings.write_byte(&b, s[i])
		i += 1
	}
	return strings.to_string(b)
}

// Converts Slack mrkdwn tokens:
//   <@U12345> / <@U12345|name>       -> @handle
//   <#C123|general> / <#C123>        -> #general
//   <!here> / <!channel> / <!everyone> -> @here / @channel / @everyone
//   <https://example.com|label>      -> [label](https://example.com)
//   <https://example.com>            -> https://example.com
// Also unescapes Slack HTML entities (&amp;, &lt;, &gt;).
convert_slack_text :: proc(
	text: string,
	user_handles: map[string]string,
	channel_names: map[string]string,
	allocator := context.temp_allocator,
) -> string {
	if text == "" {
		return ""
	}
	b := strings.builder_make(0, len(text) + 16, allocator)
	for i := 0; i < len(text); {
		if text[i] == '<' {
			end := -1
			for j := i + 1; j < len(text); j += 1 {
				if text[j] == '>' {
					end = j
					break
				}
			}
			if end > i + 1 {
				inner := text[i + 1:end]
				if strings.has_prefix(inner, "@") {
					rest := inner[1:]
					uid := rest
					fallback := ""
					if bar := strings.index_byte(rest, '|'); bar >= 0 {
						uid = rest[:bar]
						fallback = rest[bar + 1:]
					}
					if h, ok := user_handles[uid]; ok && h != "" {
						strings.write_byte(&b, '@')
						strings.write_string(&b, h)
					} else if fallback != "" {
						strings.write_byte(&b, '@')
						strings.write_string(&b, unescape_slack_entities(fallback, context.temp_allocator))
					} else {
						strings.write_byte(&b, '@')
						strings.write_string(&b, uid)
					}
					i = end + 1
					continue
				}
				if strings.has_prefix(inner, "#") {
					rest := inner[1:]
					cid := rest
					cname := ""
					if bar := strings.index_byte(rest, '|'); bar >= 0 {
						cid = rest[:bar]
						cname = rest[bar + 1:]
					}
					if cname != "" {
						strings.write_byte(&b, '#')
						strings.write_string(&b, unescape_slack_entities(cname, context.temp_allocator))
					} else if mapped, ok := channel_names[cid]; ok && mapped != "" {
						strings.write_byte(&b, '#')
						strings.write_string(&b, mapped)
					} else {
						strings.write_byte(&b, '#')
						strings.write_string(&b, cid)
					}
					i = end + 1
					continue
				}
				if strings.has_prefix(inner, "!") {
					rest := inner[1:]
					kind := rest
					label := ""
					if bar := strings.index_byte(rest, '|'); bar >= 0 {
						kind = rest[:bar]
						label = rest[bar + 1:]
					}
					if label != "" {
						clean_lbl := unescape_slack_entities(label, context.temp_allocator)
						if strings.has_prefix(kind, "subteam") && !strings.has_prefix(clean_lbl, "@") {
							strings.write_byte(&b, '@')
						}
						strings.write_string(&b, clean_lbl)
					} else {
						strings.write_byte(&b, '@')
						strings.write_string(&b, kind)
					}
					i = end + 1
					continue
				}

				// Link: <https://example.com|label> or <https://example.com>
				target := inner
				label := ""
				if bar := strings.index_byte(inner, '|'); bar >= 0 {
					target = inner[:bar]
					label = inner[bar + 1:]
				}
				url := unescape_slack_entities(target, context.temp_allocator)
				if label != "" {
					clean_lbl := unescape_slack_entities(label, context.temp_allocator)
					fmt.sbprintf(&b, "[%s](%s)", clean_lbl, url)
				} else {
					strings.write_string(&b, url)
				}
				i = end + 1
				continue
			}
		}

		if text[i] == '&' {
			if strings.has_prefix(text[i:], "&amp;") {
				strings.write_byte(&b, '&')
				i += 5
				continue
			}
			if strings.has_prefix(text[i:], "&lt;") {
				strings.write_byte(&b, '<')
				i += 4
				continue
			}
			if strings.has_prefix(text[i:], "&gt;") {
				strings.write_byte(&b, '>')
				i += 4
				continue
			}
		}

		strings.write_byte(&b, text[i])
		i += 1
	}
	return strings.to_string(b)
}

@(private)
json_obj_str :: proc(obj: json.Object, key: string) -> string {
	v, ok := obj[key]
	if !ok {
		return ""
	}
	if s, sok := v.(json.String); sok {
		return s
	}
	return ""
}

@(private)
json_obj_bool :: proc(obj: json.Object, key: string) -> bool {
	v, ok := obj[key]
	if !ok {
		return false
	}
	if bv, bok := v.(json.Boolean); bok {
		return bv
	}
	return false
}

@(private)
json_obj_value_field :: proc(obj: json.Object, key: string) -> string {
	v, ok := obj[key]
	if !ok {
		return ""
	}
	if s, sok := v.(json.String); sok {
		return s
	}
	if sub, subok := v.(json.Object); subok {
		return json_obj_str(sub, "value")
	}
	return ""
}

@(private)
json_obj_str_slice :: proc(obj: json.Object, key: string, allocator := context.temp_allocator) -> []string {
	v, ok := obj[key]
	if !ok {
		return nil
	}
	arr, aok := v.(json.Array)
	if !aok || len(arr) == 0 {
		return nil
	}
	out := make([dynamic]string, 0, len(arr), allocator)
	for item in arr {
		if s, sok := item.(json.String); sok && s != "" {
			append(&out, s)
		}
	}
	return out[:]
}

@(private)
parse_slack_users_file :: proc(
	path: string,
	allocator := context.temp_allocator,
) -> (
	users: []protocol.Slack_Import_User,
	user_handles: map[string]string,
) {
	user_handles = make(map[string]string, 32, allocator)
	data, err := os.read_entire_file(path, allocator)
	if err != nil {
		return nil, user_handles
	}
	val, perr := json.parse(data, allocator = allocator)
	if perr != .None {
		return nil, user_handles
	}
	arr, aok := val.(json.Array)
	if !aok {
		return nil, user_handles
	}

	out := make([dynamic]protocol.Slack_Import_User, 0, len(arr), allocator)
	for item in arr {
		obj, ook := item.(json.Object)
		if !ook {
			continue
		}
		uid := json_obj_str(obj, "id")
		name := json_obj_str(obj, "name")
		handle := json_obj_str(obj, "handle")
		real_name := json_obj_str(obj, "real_name")
		display_name := json_obj_str(obj, "display_name")
		email := json_obj_str(obj, "email")
		avatar_url := json_obj_str(obj, "avatar_url")
		is_bot := json_obj_bool(obj, "is_bot")

		if prof_val, has_prof := obj["profile"]; has_prof {
			if prof, pok := prof_val.(json.Object); pok {
				if display_name == "" {
					display_name = json_obj_str(prof, "display_name")
				}
				if real_name == "" {
					real_name = json_obj_str(prof, "real_name")
				}
				if email == "" {
					email = json_obj_str(prof, "email")
				}
				if avatar_url == "" {
					avatar_url = json_obj_str(prof, "image_192")
				}
				if avatar_url == "" {
					avatar_url = json_obj_str(prof, "image_72")
				}
			}
		}

		raw_h := handle
		if raw_h == "" {
			raw_h = name
		}
		if raw_h == "" && email != "" {
			if at := strings.index_byte(email, '@'); at > 0 {
				raw_h = email[:at]
			}
		}
		if raw_h == "" {
			raw_h = display_name
		}
		if raw_h == "" {
			raw_h = real_name
		}
		if raw_h == "" {
			raw_h = uid
		}
		norm_h := normalize_cli_handle(raw_h, allocator)
		if norm_h == "" {
			norm_h = "slack-user"
		}

		su := protocol.Slack_Import_User{
			id           = uid,
			handle       = norm_h,
			name         = name,
			display_name = display_name if display_name != "" else real_name,
			real_name    = real_name,
			email        = email,
			avatar_url   = avatar_url,
			is_bot       = is_bot,
		}
		append(&out, su)
		if uid != "" {
			user_handles[uid] = norm_h
		}
	}
	return out[:], user_handles
}

@(private)
parse_slack_channels_file :: proc(
	path: string,
	force_private: bool,
	allocator := context.temp_allocator,
) -> []protocol.Slack_Import_Channel {
	data, err := os.read_entire_file(path, allocator)
	if err != nil {
		return nil
	}
	val, perr := json.parse(data, allocator = allocator)
	if perr != .None {
		return nil
	}
	arr, aok := val.(json.Array)
	if !aok {
		return nil
	}

	out := make([dynamic]protocol.Slack_Import_Channel, 0, len(arr), allocator)
	for item in arr {
		obj, ook := item.(json.Object)
		if !ook {
			continue
		}
		cname := json_obj_str(obj, "name")
		if cname == "" {
			continue
		}
		is_priv := force_private || json_obj_bool(obj, "is_private") || json_obj_bool(obj, "is_group")
		sc := protocol.Slack_Import_Channel{
			id         = json_obj_str(obj, "id"),
			name       = cname,
			topic      = json_obj_value_field(obj, "topic"),
			purpose    = json_obj_value_field(obj, "purpose"),
			is_private = is_priv,
			members    = json_obj_str_slice(obj, "members", allocator),
		}
		append(&out, sc)
	}
	return out[:]
}

@(private)
is_ignored_slack_subtype :: proc(subtype: string) -> bool {
	switch subtype {
	case "channel_join", "channel_leave", "channel_purpose", "channel_topic", "channel_name",
	     "channel_archive", "channel_unarchive", "group_join", "group_leave", "group_purpose",
	     "group_topic", "group_name", "group_archive", "group_unarchive":
		return true
	}
	return false
}

@(private)
load_slack_channel_messages :: proc(
	ch_dir: string,
	user_handles: map[string]string,
	channel_names: map[string]string,
	allocator := context.temp_allocator,
) -> []protocol.Slack_Import_Message {
	entries, derr := os.read_all_directory_by_path(ch_dir, context.temp_allocator)
	if derr != nil {
		return nil
	}

	json_files := make([dynamic]string, 0, len(entries), context.temp_allocator)
	for e in entries {
		if e.type == .Regular && strings.has_suffix(e.name, ".json") {
			append(&json_files, e.fullpath)
		}
	}
	slice.sort(json_files[:])

	out := make([dynamic]protocol.Slack_Import_Message, 0, 64, allocator)
	for fpath in json_files {
		data, ferr := os.read_entire_file(fpath, allocator)
		if ferr != nil {
			continue
		}
		val, perr := json.parse(data, allocator = allocator)
		if perr != .None {
			continue
		}
		arr, aok := val.(json.Array)
		if !aok {
			continue
		}
		for item in arr {
			obj, ook := item.(json.Object)
			if !ook {
				continue
			}
			mtype := json_obj_str(obj, "type")
			if mtype != "" && mtype != "message" {
				continue
			}
			subtype := json_obj_str(obj, "subtype")
			if is_ignored_slack_subtype(subtype) {
				continue
			}

			ts := json_obj_str(obj, "ts")
			raw_text := json_obj_str(obj, "text")
			if ts == "" || strings.trim_space(raw_text) == "" {
				continue
			}
			converted := convert_slack_text(raw_text, user_handles, channel_names, allocator)
			if strings.trim_space(converted) == "" {
				continue
			}

			user_ref := json_obj_str(obj, "user")
			if user_ref == "" {
				user_ref = json_obj_str(obj, "bot_id")
			}

			reactions: []protocol.Slack_Import_Reaction
			if rx_val, has_rx := obj["reactions"]; has_rx {
				if rx_arr, rok := rx_val.(json.Array); rok && len(rx_arr) > 0 {
					rx_list := make([dynamic]protocol.Slack_Import_Reaction, 0, len(rx_arr), allocator)
					for rx_item in rx_arr {
						rx_obj, rook := rx_item.(json.Object)
						if !rook {
							continue
						}
						rname := json_obj_str(rx_obj, "name")
						rusers := json_obj_str_slice(rx_obj, "users", allocator)
						if rname != "" && len(rusers) > 0 {
							append(&rx_list, protocol.Slack_Import_Reaction{name = rname, users = rusers})
						}
					}
					reactions = rx_list[:]
				}
			}

			append(
				&out,
				protocol.Slack_Import_Message{
					ts        = ts,
					thread_ts = json_obj_str(obj, "thread_ts"),
					user      = user_ref,
					text      = converted,
					reactions = reactions,
				},
			)
		}
	}
	return out[:]
}

@(private)
extract_slack_zip :: proc(
	zip_path: string,
	allocator := context.temp_allocator,
) -> (
	tmp_root: string,
	export_dir: string,
	err_msg: string,
) {
	raw_tmp, _ := os.temp_dir(context.temp_allocator)
	base_tmp := strings.trim_right(raw_tmp, "/")
	if base_tmp == "" {
		base_tmp = "/tmp"
	}
	tmp_root = fmt.aprintf("%s/awen-slack-import-%s", base_tmp, protocol.random_hex(8, context.temp_allocator), allocator = allocator)
	if merr := os.make_directory(tmp_root); merr != nil {
		return "", "", fmt.aprintf("failed to create temp directory %s: %v", tmp_root, merr, allocator = allocator)
	}

	extracted := false
	// 1. Try `unzip -q` first.
	if state, _, _, err := os.process_exec(
		os.Process_Desc{command = {"unzip", "-q", zip_path, "-d", tmp_root}},
		context.temp_allocator,
	); err == nil && state.exited && state.exit_code == 0 {
		extracted = true
	}

	// 2. Fallback to Python zipfile module if unzip is missing or failed.
	if !extracted {
		py_script := "import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])"
		state, _, stderr_bytes, err := os.process_exec(
			os.Process_Desc{command = {"python3", "-c", py_script, zip_path, tmp_root}},
			context.temp_allocator,
		)
		if err == nil && state.exited && state.exit_code == 0 {
			extracted = true
		} else {
			_ = os.remove_all(tmp_root)
			detail := strings.trim_space(string(stderr_bytes))
			if detail == "" {
				detail = "unzip and python3 zipfile both failed"
			}
			return "", "", fmt.aprintf("failed to extract zip archive: %s", detail, allocator = allocator)
		}
	}

	// Handle archives that wrap everything in a single top-level directory.
	export_dir = tmp_root
	has_top_meta := os.is_file(fmt.tprintf("%s/users.json", tmp_root)) ||
		os.is_file(fmt.tprintf("%s/channels.json", tmp_root)) ||
		os.is_file(fmt.tprintf("%s/groups.json", tmp_root))
	if !has_top_meta {
		if entries, derr := os.read_all_directory_by_path(tmp_root, context.temp_allocator); derr == nil {
			dirs := make([dynamic]string, 0, len(entries), context.temp_allocator)
			for e in entries {
				if e.type == .Directory && !strings.has_prefix(e.name, "__MACOSX") && !strings.has_prefix(e.name, ".") {
					append(&dirs, e.fullpath)
				}
			}
			if len(dirs) == 1 {
				sub := dirs[0]
				if os.is_file(fmt.tprintf("%s/users.json", sub)) ||
				   os.is_file(fmt.tprintf("%s/channels.json", sub)) ||
				   os.is_file(fmt.tprintf("%s/groups.json", sub)) {
					export_dir = strings.clone(sub, allocator)
				}
			}
		}
	}
	return tmp_root, export_dir, ""
}

@(private)
Queued_Slack_Msg :: struct {
	channel_name: string,
	msg:          protocol.Slack_Import_Message,
}

run_import_slack :: proc(client: Client, workspace_id: string, export_path: string) -> int {
	if !os.exists(export_path) {
		fmt.eprintf(`{"error":"export path not found: %s"}` + "\n", export_path)
		return 1
	}

	tmp_root := ""
	export_dir := export_path
	defer if tmp_root != "" {
		_ = os.remove_all(tmp_root)
	}

	if os.is_file(export_path) {
		lower_path := strings.to_lower(export_path, context.temp_allocator)
		if !strings.has_suffix(lower_path, ".zip") {
			fmt.eprintln(`{"error":"export file must be a .zip archive or an extracted directory"}`)
			return 1
		}
		tr, ed, zerr := extract_slack_zip(export_path, context.allocator)
		if zerr != "" {
			fmt.eprintf(`{"error":"%s"}` + "\n", zerr)
			return 1
		}
		tmp_root = tr
		export_dir = ed
	} else if !os.is_dir(export_path) {
		fmt.eprintln(`{"error":"export path must be a directory or .zip file"}`)
		return 1
	}

	clean_dir := strings.trim_right(export_dir, "/")

	// 1. Parse users.json
	users, user_handles := parse_slack_users_file(fmt.tprintf("%s/users.json", clean_dir), context.allocator)

	// 2. Parse channels.json (and groups.json for private channels if present)
	channels_dyn := make([dynamic]protocol.Slack_Import_Channel, 0, 32, context.allocator)
	seen_channels := make(map[string]bool, 32, context.allocator)
	channel_names := make(map[string]string, 32, context.allocator)

	for ch in parse_slack_channels_file(fmt.tprintf("%s/channels.json", clean_dir), false, context.allocator) {
		append(&channels_dyn, ch)
		seen_channels[ch.name] = true
		if ch.id != "" {
			channel_names[ch.id] = ch.name
		}
	}
	for ch in parse_slack_channels_file(fmt.tprintf("%s/groups.json", clean_dir), true, context.allocator) {
		if _, exists := seen_channels[ch.name]; !exists {
			append(&channels_dyn, ch)
			seen_channels[ch.name] = true
		}
		if ch.id != "" {
			channel_names[ch.id] = ch.name
		}
	}

	// Also discover any subdirectories with *.json message files not listed in channels.json/groups.json.
	if top_entries, derr := os.read_all_directory_by_path(clean_dir, context.temp_allocator); derr == nil {
		for e in top_entries {
			if e.type != .Directory || strings.has_prefix(e.name, ".") || strings.has_prefix(e.name, "__MACOSX") {
				continue
			}
			if _, exists := seen_channels[e.name]; exists {
				continue
			}
			append(&channels_dyn, protocol.Slack_Import_Channel{name = strings.clone(e.name), is_private = false})
			seen_channels[e.name] = true
		}
	}

	// 3. Load messages for all channels, partitioning roots before replies so cross-batch threads link cleanly.
	roots := make([dynamic]Queued_Slack_Msg, 0, 128, context.allocator)
	replies := make([dynamic]Queued_Slack_Msg, 0, 128, context.allocator)

	for ch in channels_dyn {
		ch_dir := fmt.tprintf("%s/%s", clean_dir, ch.name)
		if !os.is_dir(ch_dir) {
			continue
		}
		ch_msgs := load_slack_channel_messages(ch_dir, user_handles, channel_names, context.allocator)
		for m in ch_msgs {
			if m.thread_ts != "" && m.thread_ts != m.ts {
				append(&replies, Queued_Slack_Msg{channel_name = ch.name, msg = m})
			} else {
				append(&roots, Queued_Slack_Msg{channel_name = ch.name, msg = m})
			}
		}
	}

	ordered := make([dynamic]Queued_Slack_Msg, 0, len(roots) + len(replies), context.allocator)
	for r in roots {
		append(&ordered, r)
	}
	for rp in replies {
		append(&ordered, rp)
	}

	// 4. POST batched payloads to /v1/workspaces/:id/import/slack and aggregate totals.
	endpoint := fmt.aprintf("/v1/workspaces/%s/import/slack", workspace_id)
	defer delete(endpoint)
	total: protocol.Slack_Import_Result

	send_batch :: proc(
		client: Client,
		endpoint: string,
		batch_users: []protocol.Slack_Import_User,
		batch_channels: []protocol.Slack_Import_Channel,
		batch_items: []Queued_Slack_Msg,
		total: ^protocol.Slack_Import_Result,
	) -> int {
		msg_map := make(map[string][dynamic]protocol.Slack_Import_Message, 8, context.temp_allocator)
		for item in batch_items {
			list, exists := msg_map[item.channel_name]
			if !exists {
				list = make([dynamic]protocol.Slack_Import_Message, 0, 16, context.temp_allocator)
			}
			append(&list, item.msg)
			msg_map[item.channel_name] = list
		}

		final_msgs := make(map[string][]protocol.Slack_Import_Message, len(msg_map), context.temp_allocator)
		for k, v in msg_map {
			final_msgs[k] = v[:]
		}

		req := protocol.Slack_Import_Request{
			users    = batch_users,
			channels = batch_channels,
			messages = final_msgs,
		}
		pb, merr := json.marshal(req, allocator = context.temp_allocator)
		if merr != nil {
			fmt.eprintln(`{"error":"failed to marshal Slack import batch"}`)
			return 1
		}

		st, resp_body, err := client_request(client, "POST", endpoint, string(pb))
		if err != "" {
			fmt.eprintf(`{"error":"%s"}` + "\n", err)
			return 1
		}
		if st >= 400 {
			fmt.println(resp_body)
			return 2
		}

		batch_res: protocol.Slack_Import_Result
		if uerr := json.unmarshal(transmute([]byte)resp_body, &batch_res, allocator = context.temp_allocator); uerr != nil {
			fmt.eprintf(`{"error":"failed to parse import response: %s"}` + "\n", resp_body)
			return 1
		}
		total.channels_created += batch_res.channels_created
		total.actors_created += batch_res.actors_created
		total.messages_imported += batch_res.messages_imported
		total.replies_imported += batch_res.replies_imported
		total.reactions_imported += batch_res.reactions_imported
		total.skipped += batch_res.skipped
		return 0
	}

	if len(ordered) == 0 {
		if rc := send_batch(client, endpoint, users, channels_dyn[:], nil, &total); rc != 0 {
			return rc
		}
	} else {
		idx := 0
		batch_num := 0
		for idx < len(ordered) {
			free_all(context.temp_allocator)
			start := idx
			approx_bytes := 0
			for idx < len(ordered) && (idx - start) < SLACK_IMPORT_BATCH_MAX_MESSAGES {
				est := len(ordered[idx].msg.text) + 192
				if idx > start && approx_bytes + est > SLACK_IMPORT_BATCH_MAX_BYTES {
					break
				}
				approx_bytes += est
				idx += 1
			}
			// Always send users so Slack user IDs resolve identically across batches;
			// send channel definitions on the first batch.
			batch_ch := channels_dyn[:] if batch_num == 0 else nil
			if rc := send_batch(client, endpoint, users, batch_ch, ordered[start:idx], &total); rc != 0 {
				return rc
			}
			batch_num += 1
		}
	}

	out, _ := json.marshal(total, allocator = context.temp_allocator)
	fmt.println(string(out))
	return 0
}
