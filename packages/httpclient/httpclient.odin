package httpclient

import "base:runtime"
import c "core:c/libc"
import "core:encoding/base64"
import "core:fmt"
import "core:strings"
import "vendor:curl"

Response :: struct {
	status: int,
	body:   string,
	err:    string,
}

@(private)
Write_State :: struct {
	buf:       ^[dynamic]byte,
	ctx:       runtime.Context,
	max_bytes: int,
	truncated: bool,
}

@(private)
write_callback :: proc "c" (ptr: rawptr, size: c.size_t, nmemb: c.size_t, userdata: rawptr) -> c.size_t {
	total := int(size * nmemb)
	if total <= 0 || userdata == nil {
		return 0
	}
	st := cast(^Write_State)userdata
	context = st.ctx
	// Cap response size (default 4 MiB) to prevent unbounded memory growth from untrusted upstream.
	limit := st.max_bytes if st.max_bytes > 0 else 4 * 1024 * 1024
	remaining := limit - len(st.buf)
	if remaining <= 0 {
		st.truncated = true
		return 0
	}
	if total > remaining {
		src := ([^]byte)(ptr)[:remaining]
		append(st.buf, ..src)
		st.truncated = true
		return 0
	}
	src := ([^]byte)(ptr)[:total]
	append(st.buf, ..src)
	return size * nmemb
}

basic_auth_header :: proc(user, pass: string, allocator := context.temp_allocator) -> string {
	raw := strings.concatenate({user, ":", pass}, context.temp_allocator)
	encoded := base64.encode(transmute([]byte)raw, base64.ENC_TABLE, context.temp_allocator)
	return strings.concatenate({"Authorization: Basic ", encoded}, allocator)
}

@(private = "file")
@(thread_local)
tl_curl_handle: ^curl.CURL

@(private = "file")
acquire_thread_curl :: proc() -> ^curl.CURL {
	if tl_curl_handle == nil {
		tl_curl_handle = curl.easy_init()
	} else {
		curl.easy_reset(tl_curl_handle)
	}
	return tl_curl_handle
}

do_request :: proc(
	method: string,
	url: string,
	headers: []string = nil,
	body: string = "",
	timeout_secs: int = 10,
	allocator := context.temp_allocator,
	max_bytes: int = 4 * 1024 * 1024,
) -> Response {
	handle := acquire_thread_curl()
	if handle == nil {
		return Response{err = "curl_easy_init failed"}
	}

	buf := make([dynamic]byte, 0, 2048, allocator)
	state := Write_State{buf = &buf, ctx = context, max_bytes = max_bytes}

	curl_url := strings.clone_to_cstring(url, context.temp_allocator)
	curl.easy_setopt(handle, .URL, curl_url)
	curl.easy_setopt(handle, .WRITEFUNCTION, write_callback)
	curl.easy_setopt(handle, .WRITEDATA, &state)
	curl.easy_setopt(handle, .TIMEOUT, c.long(timeout_secs))
	curl.easy_setopt(handle, .FOLLOWLOCATION, c.long(0))
	curl.easy_setopt(handle, .NOSIGNAL, c.long(1))
	curl.easy_setopt(handle, .TCP_KEEPALIVE, c.long(1))

	if method != "GET" {
		cmethod := strings.clone_to_cstring(method, context.temp_allocator)
		curl.easy_setopt(handle, .CUSTOMREQUEST, cmethod)
	}
	if len(body) > 0 {
		curl.easy_setopt(handle, .POSTFIELDS, raw_data(body))
		curl.easy_setopt(handle, .POSTFIELDSIZE, c.long(len(body)))
	}

	slist: ^curl.slist = nil
	for h in headers {
		ch := strings.clone_to_cstring(h, context.temp_allocator)
		slist = curl.slist_append(slist, ch)
	}
	if slist != nil {
		curl.easy_setopt(handle, .HTTPHEADER, slist)
	}
	defer if slist != nil {
		curl.slist_free_all(slist)
	}

	res := curl.easy_perform(handle)
	if res != .E_OK && !(res == .E_WRITE_ERROR && state.truncated) {
		return Response{err = fmt.aprintf("curl perform failed: %v", res, allocator = allocator)}
	}

	code: c.long = 0
	curl.easy_getinfo(handle, .RESPONSE_CODE, &code)
	return Response{status = int(code), body = string(buf[:])}
}

get :: proc(
	url: string,
	headers: []string = nil,
	timeout_secs: int = 10,
	allocator := context.temp_allocator,
	max_bytes: int = 4 * 1024 * 1024,
) -> Response {
	return do_request("GET", url, headers, "", timeout_secs, allocator, max_bytes)
}

post :: proc(
	url: string,
	body: string,
	headers: []string = nil,
	timeout_secs: int = 10,
	allocator := context.temp_allocator,
) -> Response {
	return do_request("POST", url, headers, body, timeout_secs, allocator)
}

patch :: proc(
	url: string,
	body: string,
	headers: []string = nil,
	timeout_secs: int = 10,
	allocator := context.temp_allocator,
) -> Response {
	return do_request("PATCH", url, headers, body, timeout_secs, allocator)
}

del :: proc(url: string, headers: []string = nil, timeout_secs: int = 10, allocator := context.temp_allocator) -> Response {
	return do_request("DELETE", url, headers, "", timeout_secs, allocator)
}

put_bytes :: proc(
	url: string,
	data: []byte,
	headers: []string = nil,
	timeout_secs: int = 60,
	allocator := context.temp_allocator,
) -> Response {
	return do_request("PUT", url, headers, string(data), timeout_secs, allocator)
}
