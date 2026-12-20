package main

import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:thread"
import "dagda:dagda/sdlhost"

import "awen:client"

SSO_Loopback_Ctx :: struct {
	app:        ^Desktop_App,
	sock:       net.TCP_Socket,
	server_url: string,
}

@(private = "file")
SSO_SUCCESS_HTML :: "HTTP/1.1 200 OK\r\n" +
	"Content-Type: text/html; charset=utf-8\r\n" +
	"Connection: close\r\n\r\n" +
	"<!doctype html><html><head><meta charset='utf-8'><title>Awen — Signed In</title>" +
	"<style>body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;" +
	"background:#0f1117;color:#eef0f6;font-family:system-ui,-apple-system,sans-serif;}" +
	".card{background:#181b25;border:1px solid #2b3040;border-radius:14px;padding:32px 36px;max-width:420px;text-align:center;}" +
	".badge{width:44px;height:44px;border-radius:12px;margin:0 auto 16px;display:flex;align-items:center;justify-content:center;" +
	"background:linear-gradient(135deg,#6366f1,#38bdf8);color:#fff;font-size:22px;font-weight:700;}" +
	"h1{margin:0 0 8px;font-size:20px;}p{margin:0;color:#9da5bc;font-size:14px;line-height:1.5;}</style></head>" +
	"<body><div class='card'><div class='badge'>A</div><h1>Signed in to Awen</h1>" +
	"<p>You can close this browser tab and return to the Awen desktop app.</p></div>" +
	"<script>setTimeout(function(){window.close();},1200);</script></body></html>"

@(private = "file")
SSO_ERROR_HTML :: "HTTP/1.1 400 Bad Request\r\n" +
	"Content-Type: text/html; charset=utf-8\r\n" +
	"Connection: close\r\n\r\n" +
	"<!doctype html><html><body style='background:#0f1117;color:#eef0f6;font-family:system-ui;padding:40px;text-align:center;'>" +
	"<h2>Sign-in callback missing code</h2><p>Please retry Sign in via Browser from Awen Desktop.</p></body></html>"

@(private = "file")
SSO_NOT_FOUND :: "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"

// Stops any active loopback SSO listener so its accept thread exits cleanly.
stop_sso_loopback :: proc(app: ^Desktop_App) {
	sock_to_close: net.TCP_Socket
	had_sock := false
	thr_to_join: ^thread.Thread

	sync.mutex_lock(&app.sso_mu)
	if app.sso_active {
		sock_to_close = app.sso_sock
		had_sock = true
		app.sso_active = false
	}
	thr_to_join = app.sso_thr
	app.sso_thr = nil
	sync.mutex_unlock(&app.sso_mu)

	if had_sock {
		net.close(sock_to_close)
	}
	if thr_to_join != nil {
		thread.join(thr_to_join)
		thread.destroy(thr_to_join)
	}
}

@(private = "file")
sso_loopback_worker :: proc(raw: rawptr) {
	ctx := (^SSO_Loopback_Ctx)(raw)
	defer {
		delete(ctx.server_url)
		free(ctx)
	}
	app := ctx.app
	lsock := ctx.sock
	defer {
		should_close := false
		sync.mutex_lock(&app.sso_mu)
		if app.sso_active && app.sso_sock == lsock {
			app.sso_active = false
			should_close = true
		}
		sync.mutex_unlock(&app.sso_mu)
		if should_close {
			net.close(lsock)
		}
	}

	// Accept requests until we receive the /auth/callback?code=... redirect (ignoring favicon.ico etc.).
	for {
		csock, _, aerr := net.accept_tcp(lsock)
		if aerr != nil {
			return
		}
		buf: [4096]u8
		n, rerr := net.recv_tcp(csock, buf[:])
		if rerr != nil || n <= 0 {
			net.close(csock)
			continue
		}
		req_str := string(buf[:n])
		line_end := strings.index(req_str, "\r\n")
		if line_end < 0 {
			line_end = strings.index_byte(req_str, '\n')
		}
		req_line := req_str[:line_end] if line_end >= 0 else req_str
		parts := strings.split(req_line, " ", context.temp_allocator)
		target := parts[1] if len(parts) >= 2 else ""

		if !strings.has_prefix(target, "/auth/callback") {
			_, _ = net.send_tcp(csock, transmute([]byte)string(SSO_NOT_FOUND))
			net.close(csock)
			free_all(context.temp_allocator)
			continue
		}

		full_url := fmt.tprintf("http://127.0.0.1%s", target)
		if code, ok := client.parse_auth_callback_code(full_url, context.temp_allocator); ok && code != "" {
			_, _ = net.send_tcp(csock, transmute([]byte)string(SSO_SUCCESS_HTML))
			net.close(csock)
			enqueue_job(app, {kind = .Exchange_Native_Code, str1 = ctx.server_url, str2 = code})
			_ = sdlhost.show_window()
			free_all(context.temp_allocator)
			return
		}

		_, _ = net.send_tcp(csock, transmute([]byte)string(SSO_ERROR_HTML))
		net.close(csock)
		set_status_banner(app, "SSO callback did not include a sign-in code — please retry")
		_ = sdlhost.request_rebuild(app.rebuild_handle)
		free_all(context.temp_allocator)
		return
	}
}

// Starts a RFC 8252 ephemeral loopback HTTP listener on 127.0.0.1:0 and opens the browser SSO URL.
// Falls back to awen://auth/callback only if binding loopback fails.
start_browser_sso :: proc(app: ^Desktop_App, server_url: string) {
	stop_sso_loopback(app)

	lsock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if lerr != nil {
		login_url := client.native_login_url(server_url, "awen://auth/callback", context.temp_allocator)
		if open_external_url(login_url) {
			set_status_banner(app, "Opened browser for SSO — waiting for awen:// callback…")
		} else {
			set_status_banner(app, "Could not launch browser — check your default browser settings")
		}
		return
	}

	bep, berr := net.bound_endpoint(lsock)
	if berr != nil || bep.port == 0 {
		net.close(lsock)
		login_url := client.native_login_url(server_url, "awen://auth/callback", context.temp_allocator)
		if open_external_url(login_url) {
			set_status_banner(app, "Opened browser for SSO — waiting for awen:// callback…")
		} else {
			set_status_banner(app, "Could not launch browser — check your default browser settings")
		}
		return
	}

	ctx := new(SSO_Loopback_Ctx)
	ctx.app = app
	ctx.sock = lsock
	ctx.server_url = strings.clone(server_url)

	sync.mutex_lock(&app.sso_mu)
	app.sso_sock = lsock
	app.sso_active = true
	app.sso_thr = thread.create_and_start_with_data(ctx, sso_loopback_worker)
	sync.mutex_unlock(&app.sso_mu)

	cb_uri := fmt.tprintf("http://127.0.0.1:%d/auth/callback", bep.port)
	login_url := client.native_login_url(server_url, cb_uri, context.temp_allocator)
	if open_external_url(login_url) {
		set_status_banner(app, "Opened browser for SSO — complete sign-in in your browser…")
	} else {
		set_status_banner(app, "Could not launch browser — check your default browser settings")
	}
}
