package cli

import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"

import "awen:protocol"

Client :: struct {
	base_url:    string,
	host:        string,
	port:        int,
	token:       string,
	client_name: string,
}

client_init :: proc(base_url, token: string, allocator := context.allocator) -> (c: Client, ok: bool) {
	u := base_url if base_url != "" else "http://127.0.0.1:8080"
	c.base_url = strings.clone(u, allocator)
	c.token = strings.clone(token, allocator)

	rest := u
	if strings.has_prefix(rest, "http://") {
		rest = rest[7:]
	} else if strings.has_prefix(rest, "https://") {
		// HTTPS requires TLS (e.g., via vendor:curl); local dev uses http://.
		return {}, false
	}
	if slash := strings.index_byte(rest, '/'); slash >= 0 {
		rest = rest[:slash]
	}

	c.port = 80
	host_slice := rest
	if colon := strings.index_byte(rest, ':'); colon >= 0 {
		host_slice = rest[:colon]
		if p, pok := strconv.parse_int(rest[colon + 1:]); pok {
			c.port = p
		}
	}
	if host_slice == "localhost" {
		host_slice = "127.0.0.1"
	}
	c.host = strings.clone(host_slice, allocator)
	return c, true
}

client_request :: proc(
	c: Client,
	method: string,
	path: string,
	body: string = "",
	allocator := context.temp_allocator,
) -> (
	status: int,
	resp_body: string,
	err_msg: string,
) {
	if !is_safe_http_path(path) {
		return 0, "", "invalid characters in request path"
	}

	sock, derr := net.dial_tcp(c.host, c.port)
	if derr != nil {
		return 0, "", fmt.aprintf("connect to %s:%d failed: %v", c.host, c.port, derr, allocator = allocator)
	}
	defer net.close(sock)

	auth_hdr := fmt.tprintf("Authorization: Bearer %s\r\n", c.token) if c.token != "" else ""
	clean_client := sanitize_client_header(c.client_name, context.temp_allocator)
	client_hdr := fmt.tprintf("X-Awen-Client: %s\r\n", clean_client) if clean_client != "" else ""
	req := fmt.tprintf(
		"%s %s HTTP/1.1\r\nHost: %s:%d\r\n%s%sContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		method,
		path,
		c.host,
		c.port,
		auth_hdr,
		client_hdr,
		len(body),
		body,
	)
	if !protocol.send_all(sock, transmute([]byte)req) {
		return 0, "", "failed to send request"
	}

	raw := make([dynamic]byte, 0, 4096, allocator)
	tmp: [4096]byte
	for {
		n, rerr := net.recv_tcp(sock, tmp[:])
		if rerr != nil || n <= 0 {
			break
		}
		append(&raw, ..tmp[:n])
	}

	text := string(raw[:])
	sep := strings.index(text, "\r\n\r\n")
	if sep < 0 {
		return 0, "", "malformed HTTP response"
	}
	line_end := strings.index(text, "\r\n")
	parts := strings.split(text[:line_end], " ", context.temp_allocator)
	if len(parts) < 2 {
		return 0, "", "malformed HTTP status line"
	}
	code, cok := strconv.parse_int(parts[1])
	if !cok {
		return 0, "", "invalid HTTP status code"
	}
	return code, text[sep + 4:], ""
}

is_safe_http_path :: proc(path: string) -> bool {
	if path == "" || path[0] != '/' {
		return false
	}
	for i := 0; i < len(path); i += 1 {
		ch := path[i]
		if ch <= 0x20 || ch == 0x7f {
			return false
		}
	}
	return true
}

// Percent-encodes a single URI path segment per RFC 3986 (encoding '/', '?', '#', '%',
// whitespace, CR/LF, and any non-unreserved byte, as well as "." / ".." traversal segments).
url_encode_path_segment :: proc(s: string, allocator := context.temp_allocator) -> string {
	if s == "." {
		return strings.clone("%2E", allocator)
	}
	if s == ".." {
		return strings.clone("%2E%2E", allocator)
	}
	b := strings.builder_make(0, len(s) * 2, allocator)
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == '.' || ch == '~' {
			strings.write_byte(&b, ch)
		} else {
			fmt.sbprintf(&b, "%%%02X", ch)
		}
	}
	return strings.to_string(b)
}

url_encode_query :: proc(s: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, len(s) * 2, allocator)
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == '.' || ch == '~' {
			strings.write_byte(&b, ch)
		} else if ch == ' ' {
			strings.write_byte(&b, '+')
		} else {
			fmt.sbprintf(&b, "%%%02X", ch)
		}
	}
	return strings.to_string(b)
}
