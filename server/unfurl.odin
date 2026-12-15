package server

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:unicode/utf8"

import "awen:httpclient"
import "awen:pq"
import "awen:protocol"

MAX_UNFURLS_PER_MESSAGE :: 2
UNFURL_MAX_BODY_BYTES :: 256 * 1024
UNFURL_TIMEOUT_SECS :: 5
UNFURL_MAX_TITLE_BYTES :: 240
UNFURL_MAX_DESC_BYTES :: 420
UNFURL_MAX_SITE_BYTES :: 120

Unfurls_Updated_Payload :: struct {
	message_id: string                 `json:"message_id"`,
	channel_id: string                 `json:"channel_id"`,
	unfurls:    []protocol.Link_Unfurl `json:"unfurls"`,
}

@(private)
is_ascii_alnum :: proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

@(private)
is_ascii_space :: proc(c: byte) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v'
}

@(private)
is_url_stop_char :: proc(c: byte) -> bool {
	if c <= 0x20 || c >= 0x7f {
		return true
	}
	switch c {
	case '<', '>', '"', '\'', '`', '{', '}', '|', '\\', '^', '[', ']':
		return true
	}
	return false
}

@(private)
has_prefix_fold :: proc(s: string, prefix: string) -> bool {
	if len(s) < len(prefix) {
		return false
	}
	for i := 0; i < len(prefix); i += 1 {
		a := s[i]
		b := prefix[i]
		if a >= 'A' && a <= 'Z' {
			a += 32
		}
		if b >= 'A' && b <= 'Z' {
			b += 32
		}
		if a != b {
			return false
		}
	}
	return true
}

// Extracts up to max_urls unique http:// or https:// URLs from a message body.
extract_urls :: proc(
	body: string,
	max_urls := MAX_UNFURLS_PER_MESSAGE,
	allocator := context.temp_allocator,
) -> []string {
	out := make([dynamic]string, 0, max_urls, allocator)
	if len(body) == 0 || max_urls <= 0 {
		return out[:]
	}

	i := 0
	for i < len(body) && len(out) < max_urls {
		scheme_len := 0
		if has_prefix_fold(body[i:], "https://") {
			scheme_len = 8
		} else if has_prefix_fold(body[i:], "http://") {
			scheme_len = 7
		}
		if scheme_len == 0 {
			i += 1
			continue
		}
		// Avoid matching inside a word like "myhttps://..."
		if i > 0 && is_ascii_alnum(body[i - 1]) {
			i += 1
			continue
		}

		start := i
		j := i + scheme_len
		open_parens := 0
		for j < len(body) {
			c := body[j]
			if is_url_stop_char(c) {
				break
			}
			if c == '(' {
				open_parens += 1
			} else if c == ')' {
				if open_parens == 0 {
					break
				}
				open_parens -= 1
			}
			j += 1
		}

		cand := body[start:j]
		// Strip trailing sentence punctuation.
		for len(cand) > scheme_len {
			last := cand[len(cand) - 1]
			if last == '.' || last == ',' || last == ';' || last == ':' || last == '!' || last == '?' {
				cand = cand[:len(cand) - 1]
			} else {
				break
			}
		}

		if len(cand) > scheme_len {
			dup := false
			for existing in out {
				if existing == cand {
					dup = true
					break
				}
			}
			if !dup {
				append(&out, strings.clone(cand, allocator))
			}
		}

		i = j
	}
	return out[:]
}

@(private)
is_all_digits :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for i := 0; i < len(s); i += 1 {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

@(private)
is_numeric_like_label :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	if len(s) >= 2 && s[0] == '0' && (s[1] == 'x' || s[1] == 'X') {
		if len(s) == 2 {
			return false
		}
		for i := 2; i < len(s); i += 1 {
			c := s[i]
			if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
				return false
			}
		}
		return true
	}
	return is_all_digits(s)
}

@(private)
is_private_or_reserved_ipv4 :: proc(a, b, c, d: int) -> bool {
	_ = d
	if a == 0 || a == 10 || a == 127 || a >= 224 {
		return true
	}
	if a == 100 && b >= 64 && b <= 127 {
		return true
	}
	if a == 169 && b == 254 {
		return true
	}
	if a == 172 && b >= 16 && b <= 31 {
		return true
	}
	if a == 192 && b == 168 {
		return true
	}
	if a == 192 && b == 0 && (c == 0 || c == 2) {
		return true
	}
	if a == 198 && (b == 18 || b == 19) {
		return true
	}
	if a == 198 && b == 51 && c == 100 {
		return true
	}
	if a == 203 && b == 0 && c == 113 {
		return true
	}
	return false
}

@(private)
parse_ipv6_groups :: proc(raw: string) -> (groups: [8]u16, ok: bool) {
	if len(raw) == 0 {
		return {}, false
	}
	// Reject zone IDs and IPv4-embedded IPv6 literals to block ::ffff:127.0.0.1 bypasses.
	for i := 0; i < len(raw); i += 1 {
		if raw[i] == '%' || raw[i] == '.' {
			return {}, false
		}
	}

	double_idx := strings.index(raw, "::")
	if double_idx >= 0 {
		// At most one "::" is allowed.
		if strings.index(raw[double_idx + 2:], "::") >= 0 {
			return {}, false
		}
		left_str := raw[:double_idx]
		right_str := raw[double_idx + 2:]

		left_count := 0
		if left_str != "" {
			parts := strings.split(left_str, ":", context.temp_allocator)
			if len(parts) > 8 {
				return {}, false
			}
			for p in parts {
				if len(p) == 0 || len(p) > 4 {
					return {}, false
				}
				v, pok := strconv.parse_u64_of_base(p, 16)
				if !pok || v > 0xffff {
					return {}, false
				}
				groups[left_count] = u16(v)
				left_count += 1
			}
		}

		right_vals: [8]u16
		right_count := 0
		if right_str != "" {
			parts := strings.split(right_str, ":", context.temp_allocator)
			if len(parts) > 8 {
				return {}, false
			}
			for p in parts {
				if len(p) == 0 || len(p) > 4 {
					return {}, false
				}
				v, pok := strconv.parse_u64_of_base(p, 16)
				if !pok || v > 0xffff {
					return {}, false
				}
				right_vals[right_count] = u16(v)
				right_count += 1
			}
		}

		if left_count + right_count > 8 {
			return {}, false
		}
		start_right := 8 - right_count
		for k := 0; k < right_count; k += 1 {
			groups[start_right + k] = right_vals[k]
		}
		return groups, true
	}

	parts := strings.split(raw, ":", context.temp_allocator)
	if len(parts) != 8 {
		return {}, false
	}
	for p, idx in parts {
		if len(p) == 0 || len(p) > 4 {
			return {}, false
		}
		v, pok := strconv.parse_u64_of_base(p, 16)
		if !pok || v > 0xffff {
			return {}, false
		}
		groups[idx] = u16(v)
	}
	return groups, true
}

@(private)
is_private_or_reserved_ipv6 :: proc(groups: [8]u16) -> bool {
	// :: (unspecified) and ::1 (loopback) and ::/96 (IPv4-compatible)
	first_six_zero :=
		groups[0] == 0 &&
		groups[1] == 0 &&
		groups[2] == 0 &&
		groups[3] == 0 &&
		groups[4] == 0 &&
		groups[5] == 0
	if first_six_zero {
		return true
	}
	// ::ffff:0:0/96 (IPv4-mapped IPv6, e.g., ::ffff:7f00:1)
	if groups[0] == 0 && groups[1] == 0 && groups[2] == 0 && groups[3] == 0 && groups[4] == 0 && groups[5] == 0xffff {
		return true
	}
	// fc00::/7 (Unique Local Address)
	if (groups[0] & 0xfe00) == 0xfc00 {
		return true
	}
	// fe80::/10 (Link-local) and fec0::/10 (Site-local)
	if (groups[0] & 0xffc0) == 0xfe80 || (groups[0] & 0xffc0) == 0xfec0 {
		return true
	}
	// ff00::/8 (Multicast)
	if (groups[0] & 0xff00) == 0xff00 {
		return true
	}
	// 0100::/64 (Discard-only)
	if groups[0] == 0x0100 && groups[1] == 0 && groups[2] == 0 && groups[3] == 0 {
		return true
	}
	// 2001:db8::/32 (Documentation)
	if groups[0] == 0x2001 && groups[1] == 0x0db8 {
		return true
	}
	return false
}

// SSRF safety check run BEFORE fetching any URL for link unfurling.
// Rejects non-http/https schemes, localhost, *.local, *.internal, private/loopback/link-local IPv4/IPv6,
// cloud metadata endpoints, and numeric/hex shorthand IP tricks.
is_safe_unfurl_url :: proc(raw_url: string) -> bool {
	u := strings.trim_space(raw_url)
	if len(u) == 0 || len(u) > 2048 {
		return false
	}
	for i := 0; i < len(u); i += 1 {
		if u[i] <= 0x20 || u[i] == 0x7f {
			return false
		}
	}

	rest := ""
	if has_prefix_fold(u, "https://") {
		rest = u[8:]
	} else if has_prefix_fold(u, "http://") {
		rest = u[7:]
	} else {
		return false
	}

	// Authority ends at '/', '?', or '#'.
	auth_end := len(rest)
	for i := 0; i < len(rest); i += 1 {
		if rest[i] == '/' || rest[i] == '?' || rest[i] == '#' {
			auth_end = i
			break
		}
	}
	authority := rest[:auth_end]
	if len(authority) == 0 {
		return false
	}
	// Reject userinfo (@) in authority to prevent parser confusion (e.g. http://safe.com@127.0.0.1/).
	if strings.index_byte(authority, '@') >= 0 {
		return false
	}

	host := ""
	is_ipv6 := false
	if authority[0] == '[' {
		close_idx := strings.index_byte(authority, ']')
		if close_idx <= 1 {
			return false
		}
		host = authority[1:close_idx]
		is_ipv6 = true
		after := authority[close_idx + 1:]
		if len(after) > 0 {
			if after[0] != ':' || !is_all_digits(after[1:]) {
				return false
			}
			p, pok := strconv.parse_int(after[1:])
			if !pok || p <= 0 || p > 65535 {
				return false
			}
		}
	} else {
		colon_idx := strings.index_byte(authority, ':')
		if colon_idx >= 0 {
			host = authority[:colon_idx]
			port_str := authority[colon_idx + 1:]
			if !is_all_digits(port_str) {
				return false
			}
			p, pok := strconv.parse_int(port_str)
			if !pok || p <= 0 || p > 65535 {
				return false
			}
		} else {
			host = authority
		}
	}

	if len(host) == 0 {
		return false
	}

	if is_ipv6 {
		groups, ok := parse_ipv6_groups(strings.to_lower(host, context.temp_allocator))
		if !ok {
			return false
		}
		return !is_private_or_reserved_ipv6(groups)
	}

	lower := strings.to_lower(host, context.temp_allocator)
	// Strip trailing FQDN dot(s).
	for len(lower) > 0 && lower[len(lower) - 1] == '.' {
		lower = lower[:len(lower) - 1]
	}
	if len(lower) == 0 {
		return false
	}

	// Must have at least one dot (blocks "localhost", "metadata", "postgres", "redis", numeric single-int IPs).
	if strings.index_byte(lower, '.') < 0 {
		return false
	}

	// Block localhost & local/internal/metadata suffixes.
	if lower == "localhost" ||
	   strings.has_suffix(lower, ".localhost") ||
	   strings.has_suffix(lower, ".local") ||
	   strings.has_suffix(lower, ".localdomain") ||
	   strings.has_suffix(lower, ".internal") ||
	   strings.has_suffix(lower, ".home.arpa") ||
	   lower == "metadata.goog" ||
	   strings.has_suffix(lower, ".metadata.goog") {
		return false
	}

	labels := strings.split(lower, ".", context.temp_allocator)
	all_numeric := true
	for lbl in labels {
		if len(lbl) == 0 {
			return false
		}
		for i := 0; i < len(lbl); i += 1 {
			c := lbl[i]
			if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-') {
				return false
			}
		}
		if !is_numeric_like_label(lbl) {
			all_numeric = false
		}
	}

	if all_numeric {
		// Reject shorthand IPv4 like 127.1 or hex/octal IPv4 like 0177.0.0.1.
		if len(labels) != 4 {
			return false
		}
		octets: [4]int
		for lbl, idx in labels {
			if !is_all_digits(lbl) {
				return false
			}
			if len(lbl) > 1 && lbl[0] == '0' {
				return false
			}
			v, pok := strconv.parse_int(lbl)
			if !pok || v < 0 || v > 255 {
				return false
			}
			octets[idx] = v
		}
		return !is_private_or_reserved_ipv4(octets[0], octets[1], octets[2], octets[3])
	}

	return true
}

// Single-pass HTML entity unescaper (named + decimal/hex numeric entities).
unescape_html_entities :: proc(input: string, allocator := context.temp_allocator) -> string {
	if strings.index_byte(input, '&') < 0 {
		return strings.clone(input, allocator)
	}
	b := strings.builder_make(0, len(input), allocator)
	i := 0
	for i < len(input) {
		if input[i] != '&' {
			strings.write_byte(&b, input[i])
			i += 1
			continue
		}
		semi := -1
		max_end := min(len(input), i + 12)
		for j := i + 1; j < max_end; j += 1 {
			if input[j] == ';' {
				semi = j
				break
			}
			if input[j] == '&' || is_ascii_space(input[j]) {
				break
			}
		}
		if semi < 0 {
			strings.write_byte(&b, '&')
			i += 1
			continue
		}

		ent := input[i + 1 : semi]
		decoded := false
		if len(ent) >= 2 && ent[0] == '#' {
			code: u64 = 0
			ok := false
			if len(ent) >= 3 && (ent[1] == 'x' || ent[1] == 'X') {
				code, ok = strconv.parse_u64_of_base(ent[2:], 16)
			} else {
				code, ok = strconv.parse_u64_of_base(ent[1:], 10)
			}
			if ok && code > 0 && code <= 0x10FFFF && !(code >= 0xD800 && code <= 0xDFFF) {
				enc, n := utf8.encode_rune(rune(code))
				strings.write_bytes(&b, enc[:n])
				decoded = true
			}
		} else {
			switch ent {
			case "amp":
				strings.write_byte(&b, '&')
				decoded = true
			case "lt":
				strings.write_byte(&b, '<')
				decoded = true
			case "gt":
				strings.write_byte(&b, '>')
				decoded = true
			case "quot":
				strings.write_byte(&b, '"')
				decoded = true
			case "apos":
				strings.write_byte(&b, '\'')
				decoded = true
			case "nbsp":
				strings.write_byte(&b, ' ')
				decoded = true
			case "mdash":
				strings.write_string(&b, "—")
				decoded = true
			case "ndash":
				strings.write_string(&b, "–")
				decoded = true
			case "hellip":
				strings.write_string(&b, "…")
				decoded = true
			case "rsquo":
				strings.write_string(&b, "’")
				decoded = true
			case "lsquo":
				strings.write_string(&b, "‘")
				decoded = true
			case "rdquo":
				strings.write_string(&b, "”")
				decoded = true
			case "ldquo":
				strings.write_string(&b, "“")
				decoded = true
			case "copy":
				strings.write_string(&b, "©")
				decoded = true
			}
		}

		if decoded {
			i = semi + 1
		} else {
			strings.write_byte(&b, '&')
			i += 1
		}
	}
	return strings.to_string(b)
}

@(private)
clean_og_text :: proc(raw: string, max_bytes: int, allocator := context.temp_allocator) -> string {
	unescaped := unescape_html_entities(raw, context.temp_allocator)
	// Collapse runs of whitespace to single spaces.
	b := strings.builder_make(0, min(len(unescaped), max_bytes), context.temp_allocator)
	in_space := true
	for i := 0; i < len(unescaped); i += 1 {
		c := unescaped[i]
		if is_ascii_space(c) {
			if !in_space {
				strings.write_byte(&b, ' ')
				in_space = true
			}
		} else {
			strings.write_byte(&b, c)
			in_space = false
		}
	}
	cleaned := strings.trim_space(strings.to_string(b))
	if len(cleaned) <= max_bytes {
		return strings.clone(cleaned, allocator)
	}
	// Truncate cleanly on a UTF-8 rune boundary.
	cut := max_bytes
	for cut > 0 && (cleaned[cut] & 0xC0) == 0x80 {
		cut -= 1
	}
	return strings.clone(strings.trim_space(cleaned[:cut]), allocator)
}

@(private)
resolve_image_url :: proc(page_url: string, raw_img: string, allocator := context.temp_allocator) -> string {
	img := strings.trim_space(unescape_html_entities(raw_img, context.temp_allocator))
	if img == "" {
		return ""
	}
	if has_prefix_fold(img, "https://") || has_prefix_fold(img, "http://") {
		return strings.clone(img, allocator)
	}
	scheme := "https"
	rest := ""
	if has_prefix_fold(page_url, "https://") {
		scheme = "https"
		rest = page_url[8:]
	} else if has_prefix_fold(page_url, "http://") {
		scheme = "http"
		rest = page_url[7:]
	} else {
		return ""
	}
	if strings.has_prefix(img, "//") {
		return fmt.aprintf("%s:%s", scheme, img, allocator = allocator)
	}
	if strings.has_prefix(img, "/") {
		host_end := len(rest)
		for i := 0; i < len(rest); i += 1 {
			if rest[i] == '/' || rest[i] == '?' || rest[i] == '#' {
				host_end = i
				break
			}
		}
		origin := rest[:host_end]
		if origin == "" {
			return ""
		}
		return fmt.aprintf("%s://%s%s", scheme, origin, img, allocator = allocator)
	}
	// Reject non-http(s) schemes like javascript: or data:
	return ""
}

@(private)
parse_tag_attrs :: proc(tag_inner: string) -> (prop_val: string, name_val: string, content_val: string) {
	i := 0
	for i < len(tag_inner) {
		for i < len(tag_inner) && (is_ascii_space(tag_inner[i]) || tag_inner[i] == '/') {
			i += 1
		}
		if i >= len(tag_inner) {
			break
		}
		key_start := i
		for i < len(tag_inner) && !is_ascii_space(tag_inner[i]) && tag_inner[i] != '=' && tag_inner[i] != '/' {
			i += 1
		}
		key := strings.to_lower(tag_inner[key_start:i], context.temp_allocator)
		for i < len(tag_inner) && is_ascii_space(tag_inner[i]) {
			i += 1
		}
		val := ""
		if i < len(tag_inner) && tag_inner[i] == '=' {
			i += 1
			for i < len(tag_inner) && is_ascii_space(tag_inner[i]) {
				i += 1
			}
			if i < len(tag_inner) && (tag_inner[i] == '"' || tag_inner[i] == '\'') {
				q := tag_inner[i]
				i += 1
				val_start := i
				for i < len(tag_inner) && tag_inner[i] != q {
					i += 1
				}
				val = tag_inner[val_start:i]
				if i < len(tag_inner) && tag_inner[i] == q {
					i += 1
				}
			} else {
				val_start := i
				for i < len(tag_inner) && !is_ascii_space(tag_inner[i]) && tag_inner[i] != '/' {
					i += 1
				}
				val = tag_inner[val_start:i]
			}
		}

		switch key {
		case "property":
			prop_val = val
		case "name":
			name_val = val
		case "content":
			content_val = val
		}
	}
	return prop_val, name_val, content_val
}

@(private)
find_tag_close :: proc(html: string, start: int) -> int {
	in_quote: byte = 0
	for i := start; i < len(html); i += 1 {
		c := html[i]
		if in_quote != 0 {
			if c == in_quote {
				in_quote = 0
			}
			continue
		}
		if c == '"' || c == '\'' {
			in_quote = c
			continue
		}
		if c == '>' {
			return i
		}
	}
	return -1
}

// Parses Open Graph metadata (<meta property="og:title|og:description|og:image|og:site_name">)
// with fallbacks to Twitter/standard meta description and <title>...</title>.
parse_og_metadata :: proc(
	page_url: string,
	html: string,
	allocator := context.temp_allocator,
) -> (
	unfurl: protocol.Link_Unfurl,
	ok: bool,
) {
	if len(html) == 0 {
		return {}, false
	}

	og_title := ""
	tw_title := ""
	html_title := ""
	og_desc := ""
	tw_desc := ""
	meta_desc := ""
	og_site := ""
	og_image := ""
	tw_image := ""

	i := 0
	for i < len(html) {
		lt := strings.index_byte(html[i:], '<')
		if lt < 0 {
			break
		}
		pos := i + lt
		if pos + 1 >= len(html) {
			break
		}

		// Skip HTML comments <!-- ... -->
		if has_prefix_fold(html[pos:], "<!--") {
			end_c := strings.index(html[pos + 4:], "-->")
			if end_c < 0 {
				break
			}
			i = pos + 4 + end_c + 3
			continue
		}

		// <meta ...>
		if has_prefix_fold(html[pos:], "<meta") && pos + 5 < len(html) && (is_ascii_space(html[pos + 5]) || html[pos + 5] == '/') {
			gt := find_tag_close(html, pos + 5)
			if gt < 0 {
				break
			}
			prop_v, name_v, content_v := parse_tag_attrs(html[pos + 5 : gt])
			key := strings.to_lower(strings.trim_space(prop_v if prop_v != "" else name_v), context.temp_allocator)
			if content_v != "" {
				switch key {
				case "og:title":
					if og_title == "" {
						og_title = content_v
					}
				case "twitter:title":
					if tw_title == "" {
						tw_title = content_v
					}
				case "og:description":
					if og_desc == "" {
						og_desc = content_v
					}
				case "twitter:description":
					if tw_desc == "" {
						tw_desc = content_v
					}
				case "description":
					if meta_desc == "" {
						meta_desc = content_v
					}
				case "og:site_name":
					if og_site == "" {
						og_site = content_v
					}
				case "og:image", "og:image:secure_url":
					if og_image == "" {
						og_image = content_v
					}
				case "twitter:image", "twitter:image:src":
					if tw_image == "" {
						tw_image = content_v
					}
				}
			}
			i = gt + 1
			continue
		}

		// <title>...</title>
		if html_title == "" && has_prefix_fold(html[pos:], "<title") && pos + 6 < len(html) && (html[pos + 6] == '>' || is_ascii_space(html[pos + 6])) {
			gt := find_tag_close(html, pos + 6)
			if gt < 0 {
				break
			}
			// Find </title> case-insensitively.
			scan := gt + 1
			close_pos := -1
			for scan < len(html) {
				next_lt := strings.index_byte(html[scan:], '<')
				if next_lt < 0 {
					break
				}
				cand := scan + next_lt
				if has_prefix_fold(html[cand:], "</title") {
					close_pos = cand
					break
				}
				scan = cand + 1
			}
			if close_pos >= gt + 1 {
				html_title = html[gt + 1 : close_pos]
				i = close_pos + 7
				continue
			}
			i = gt + 1
			continue
		}

		i = pos + 1
	}

	raw_title := og_title if og_title != "" else (tw_title if tw_title != "" else html_title)
	raw_desc := og_desc if og_desc != "" else (tw_desc if tw_desc != "" else meta_desc)
	raw_image := og_image if og_image != "" else tw_image

	title := clean_og_text(raw_title, UNFURL_MAX_TITLE_BYTES, allocator)
	desc := clean_og_text(raw_desc, UNFURL_MAX_DESC_BYTES, allocator)
	site := clean_og_text(og_site, UNFURL_MAX_SITE_BYTES, allocator)
	img := resolve_image_url(page_url, raw_image, allocator)

	if title == "" && desc == "" {
		return {}, false
	}

	return protocol.Link_Unfurl{
		url         = strings.clone(page_url, allocator),
		title       = title,
		description = desc,
		site_name   = site,
		image_url   = img,
	}, true
}

@(private)
resolve_message_unfurls_locked :: proc(
	s: ^Store,
	message_id: string,
	allocator := context.temp_allocator,
) -> []protocol.Link_Unfurl {
	if s.unfurls_dismissed[message_id] {
		return nil
	}
	list, ok := s.unfurls[message_id]
	if !ok || len(list) == 0 {
		return nil
	}
	out := make([]protocol.Link_Unfurl, len(list), allocator)
	for u, idx in list {
		out[idx] = u
	}
	return out
}

store_set_message_unfurls :: proc(
	s: ^Store,
	message_id: string,
	items: []protocol.Link_Unfurl,
) -> (
	evt: protocol.Event,
	changed: bool,
) {
	if len(items) == 0 {
		return {}, false
	}

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	m, mok := s.messages[message_id]
	if !mok || m.deleted_at != 0 {
		return {}, false
	}
	if s.unfurls_dismissed[message_id] {
		return {}, false
	}

	if old, has_old := s.unfurls[message_id]; has_old {
		delete(old)
	}
	owned := make([dynamic]protocol.Link_Unfurl, 0, len(items))
	now := protocol.now_unix()
	for u in items {
		cloned := protocol.Link_Unfurl{
			url         = strings.clone(u.url),
			title       = strings.clone(u.title),
			description = strings.clone(u.description),
			site_name   = strings.clone(u.site_name),
			image_url   = strings.clone(u.image_url),
		}
		append(&owned, cloned)
		if s.pg != nil {
			_ = pg_exec_checked(
				s.pg,
				"INSERT INTO message_unfurls (message_id, url, title, description, site_name, image_url, dismissed, created_at) VALUES ($1, $2, $3, $4, $5, $6, FALSE, $7) ON CONFLICT (message_id, url) DO UPDATE SET title = EXCLUDED.title, description = EXCLUDED.description, site_name = EXCLUDED.site_name, image_url = EXCLUDED.image_url, dismissed = FALSE",
				{
					m.id,
					cloned.url,
					cloned.title,
					cloned.description,
					cloned.site_name,
					cloned.image_url,
					fmt.tprintf("%d", now),
				},
			)
		}
	}
	s.unfurls[strings.clone(m.id)] = owned

	evt = append_event_locked(
		s,
		m.workspace_id,
		m.channel_id,
		m.author_id,
		"message.unfurls_updated",
		Unfurls_Updated_Payload{
			message_id = m.id,
			channel_id = m.channel_id,
			unfurls    = owned[:],
		},
	)
	return evt, true
}

store_dismiss_message_unfurls :: proc(
	s: ^Store,
	actor: protocol.Actor,
	message_id: string,
) -> (
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	m, mok := s.messages[message_id]
	if !mok || m.deleted_at != 0 || m.workspace_id != actor.workspace_id {
		return {}, "message not found"
	}
	ch, cok := s.channels[m.channel_id]
	if m.author_id != actor.id && (!cok || !can_access_channel_locked(s, actor, ch)) {
		return {}, "message not found"
	}

	if !(m.id in s.unfurls_dismissed) {
		s.unfurls_dismissed[strings.clone(m.id)] = true
	} else {
		s.unfurls_dismissed[m.id] = true
	}
	if old, has_old := s.unfurls[m.id]; has_old {
		delete(old)
		delete_key(&s.unfurls, m.id)
	}

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"UPDATE message_unfurls SET dismissed = TRUE WHERE message_id = $1",
			{m.id},
		)
	}

	empty := make([]protocol.Link_Unfurl, 0, context.temp_allocator)
	evt = append_event_locked(
		s,
		m.workspace_id,
		m.channel_id,
		actor.id,
		"message.unfurls_updated",
		Unfurls_Updated_Payload{
			message_id = m.id,
			channel_id = m.channel_id,
			unfurls    = empty,
		},
	)
	return evt, ""
}

@(private)
Unfurl_Job :: struct {
	srv:        ^Server,
	message_id: string,
	urls:       []string,
}

unfurl_dispatch_message :: proc(srv: ^Server, msg: protocol.Message) {
	if srv.cfg.disable_unfurl_fetch || env_bool("AWEN_DISABLE_UNFURL_FETCH", false) {
		return
	}
	when ODIN_TEST {
		if !srv.cfg.enable_unfurl_in_test {
			return
		}
	}

	extracted := extract_urls(msg.body, MAX_UNFURLS_PER_MESSAGE, context.temp_allocator)
	if len(extracted) == 0 {
		return
	}

	allowed := make([dynamic]string, 0, len(extracted))
	for u in extracted {
		safe := is_safe_unfurl_url(u)
		when ODIN_TEST {
			if !safe && srv.cfg.enable_unfurl_in_test && (has_prefix_fold(u, "http://127.0.0.1:") || has_prefix_fold(u, "http://localhost:")) {
				safe = true
			}
		}
		if safe {
			append(&allowed, strings.clone(u))
		}
	}
	if len(allowed) == 0 {
		delete(allowed)
		return
	}

	if !sync.atomic_load(&srv.running) {
		for u in allowed {
			delete(u)
		}
		delete(allowed)
		return
	}

	job := new(Unfurl_Job)
	job.srv = srv
	job.message_id = strings.clone(msg.id)
	job.urls = allowed[:]

	sync.atomic_add(&srv.active_workers, 1)
	if thr := thread.create_and_start_with_poly_data(job, unfurl_fetch_worker, self_cleanup = true); thr == nil {
		sync.atomic_sub(&srv.active_workers, 1)
		for u in job.urls {
			delete(u)
		}
		delete(job.urls)
		delete(job.message_id)
		free(job)
	}
}

@(private)
unfurl_fetch_worker :: proc(job: ^Unfurl_Job) {
	srv := job.srv
	defer {
		for u in job.urls {
			delete(u)
		}
		delete(job.urls)
		delete(job.message_id)
		free(job)
		free_all(context.temp_allocator)
		sync.atomic_sub(&srv.active_workers, 1)
	}

	results := make([dynamic]protocol.Link_Unfurl, 0, len(job.urls), context.temp_allocator)
	headers := []string{
		"User-Agent: AwenBot/1.0 (+https://visioffice.app)",
		"Accept: text/html,application/xhtml+xml;q=0.9,*/*;q=0.1",
	}

	for u in job.urls {
		if !sync.atomic_load(&job.srv.running) {
			return
		}
		resp := httpclient.get(u, headers, UNFURL_TIMEOUT_SECS, context.temp_allocator, max_bytes = UNFURL_MAX_BODY_BYTES)
		if resp.err != "" || resp.status < 200 || resp.status >= 300 || len(resp.body) == 0 {
			continue
		}
		if unfurl, ok := parse_og_metadata(u, resp.body, context.temp_allocator); ok {
			append(&results, unfurl)
		}
	}

	if len(results) == 0 || !sync.atomic_load(&job.srv.running) {
		return
	}

	evt, changed := store_set_message_unfurls(&job.srv.store, job.message_id, results[:])
	if changed && sync.atomic_load(&job.srv.running) {
		hub_broadcast_event(&job.srv.hub, evt)
	}
}
