package main

import "core:fmt"
import "core:math"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"
import "dagda:dagda/update"

// In-app auto-updater powered by dagda:dagda/update (signed Ed25519 manifests).
// Release builds pass -define:AWEN_APP_VERSION=<semver> to match package.json.
AWEN_APP_VERSION         :: #config(AWEN_APP_VERSION, "0.6.2")
AWEN_UPDATE_PUBLIC_KEY   :: #config(AWEN_UPDATE_PUBLIC_KEY, "a77b65e2c27dff1171e529fa2bc7721bf1a0ae340f59b345f69c6d19c307a10d")
AWEN_UPDATE_MANIFEST_URL :: #config(AWEN_UPDATE_MANIFEST_URL, "https://github.com/VisiOffice/awen/releases/latest/download/update.json")

// Reserved Object_Id range for Auto-Updater UI & menu item: 7_500 .. 7_549.
ID_UPD_BANNER_BG      :: dagda.Object_Id(7_500)
ID_UPD_BANNER_DIV     :: dagda.Object_Id(7_501)
ID_UPD_BANNER_DOT     :: dagda.Object_Id(7_502)
ID_UPD_BANNER_TXT     :: dagda.Object_Id(7_503)
ID_UPD_PRIMARY_BTN    :: dagda.Object_Id(7_504)
ID_UPD_DISMISS_BTN    :: dagda.Object_Id(7_505)
ID_MENU_CHECK_UPDATES :: dagda.Object_Id(7_510)

UPDATE_BANNER_H :: f32(36)

Updater_UI_State :: struct {
	updater:            update.Updater,
	initialized:        bool,
	auto_check_enabled: bool,
	manual_check:       bool,
	dismissed_ver:      [64]u8,
	dismissed_ver_len:  int,
	banner_dismissed:   bool,
	banner_buf:         [256]u8,
	primary_btn_buf:    [64]u8,
	dismiss_btn_buf:    [32]u8,
	// Test-only status override so unit tests can inspect every banner state offline.
	has_test_status:    bool,
	test_status:        update.Status,
}

updater_init :: proc(app: ^Desktop_App, state_dir := "") {
	update.init(&app.upd.updater, {
		manifest_url    = AWEN_UPDATE_MANIFEST_URL,
		public_key      = AWEN_UPDATE_PUBLIC_KEY,
		app_id          = APP_ID,
		current_version = AWEN_APP_VERSION,
		on_change       = on_update_change,
		user_data       = app,
		state_dir       = state_dir,
	})
	app.upd.initialized = true
}

updater_destroy :: proc(app: ^Desktop_App) {
	if !app.upd.initialized {
		return
	}
	update.destroy(&app.upd.updater)
	app.upd.initialized = false
}

@(private = "file")
on_update_change :: proc(ud: rawptr, s: update.Status) {
	app := (^Desktop_App)(ud)
	#partial switch s.state {
	case .Available, .Ready:
		if !updater_is_version_dismissed(app, s.version) {
			app.upd.banner_dismissed = false
		}
	case .Downloading, .Verifying, .Installing, .Installed, .Relaunching:
		app.upd.banner_dismissed = false
	case .Up_To_Date:
		if app.upd.manual_check {
			app.upd.banner_dismissed = false
		}
	case .Failed:
		if app.upd.manual_check || len(s.version) > 0 {
			app.upd.banner_dismissed = false
		}
	}
}

updater_trigger_startup_check :: proc(app: ^Desktop_App) {
	if !app.upd.initialized || !app.upd.auto_check_enabled {
		return
	}
	app.upd.manual_check = false
	_ = update.check(&app.upd.updater)
}

updater_manual_check :: proc(app: ^Desktop_App) -> bool {
	if !app.upd.initialized {
		return false
	}
	app.upd.manual_check = true
	app.upd.banner_dismissed = false
	app.upd.dismissed_ver_len = 0
	s := update.status(&app.upd.updater)
	if s.state == .Ready || s.state == .Downloading || s.state == .Verifying || s.state == .Installing || s.state == .Relaunching {
		return true
	}
	return update.check(&app.upd.updater)
}

updater_current_status :: proc(app: ^Desktop_App) -> update.Status {
	if app.upd.has_test_status {
		return app.upd.test_status
	}
	if !app.upd.initialized {
		return {}
	}
	return update.status(&app.upd.updater)
}

updater_is_version_dismissed :: proc(app: ^Desktop_App, version: string) -> bool {
	if app.upd.dismissed_ver_len <= 0 || len(version) == 0 {
		return false
	}
	return string(app.upd.dismissed_ver[:app.upd.dismissed_ver_len]) == version
}

updater_banner_visible :: proc(app: ^Desktop_App, s: update.Status) -> bool {
	if !app.upd.initialized && !app.upd.has_test_status {
		return false
	}
	switch s.state {
	case .Idle:
		return false
	case .Checking:
		return app.upd.manual_check
	case .Up_To_Date:
		return app.upd.manual_check && !app.upd.banner_dismissed
	case .Available:
		return !updater_is_version_dismissed(app, s.version)
	case .Downloading, .Verifying, .Installing, .Relaunching, .Installed:
		return true
	case .Ready:
		return !updater_is_version_dismissed(app, s.version)
	case .Failed:
		if app.upd.banner_dismissed || s.error == .Cancelled {
			return false
		}
		if s.error == .Not_Configured {
			return app.upd.manual_check
		}
		return app.upd.manual_check || len(s.version) > 0
	}
	return false
}

// Emits a sleek 36px update bar across the top of the window when an update is active
// (or when a manual check is showing feedback). Returns the new top_y below the bar.
build_update_banner :: proc(app: ^Desktop_App, c: ^Builder_Cursor, win: dagda.Size, top_y: f32) -> f32 {
	s := updater_current_status(app)
	if !updater_banner_visible(app, s) {
		return top_y
	}

	t := app.theme
	msg := ""
	primary_txt := ""
	dismiss_txt := ""
	primary_accent := false
	is_err := false
	dot_col := t.accent

	switch s.state {
	case .Idle:
		return top_y
	case .Checking:
		msg = fmt.bprintf(app.upd.banner_buf[:], "Checking for updates…")
	case .Up_To_Date:
		ver := s.current_version if len(s.current_version) > 0 else AWEN_APP_VERSION
		msg = fmt.bprintf(app.upd.banner_buf[:], "Awen %s is up to date", ver)
		dismiss_txt = "×"
		dot_col = t.online_green
	case .Available:
		msg = fmt.bprintf(app.upd.banner_buf[:], "Awen %s is available", s.version)
		primary_txt = "Update"
		primary_accent = true
		dismiss_txt = "×"
	case .Downloading:
		if s.total > 0 {
			pct := clamp(s.downloaded * 100 / s.total, 0, 100)
			msg = fmt.bprintf(app.upd.banner_buf[:], "Downloading Awen %s… %d%%", s.version, pct)
		} else {
			msg = fmt.bprintf(app.upd.banner_buf[:], "Downloading Awen %s…", s.version)
		}
		primary_txt = "Cancel"
	case .Verifying:
		msg = fmt.bprintf(app.upd.banner_buf[:], "Verifying Awen %s…", s.version)
	case .Ready:
		if s.error != .None && len(s.detail) > 0 {
			msg = fmt.bprintf(app.upd.banner_buf[:], "Couldn't install Awen %s: %s", s.version, s.detail)
			is_err = true
			dot_col = t.danger
		} else {
			msg = fmt.bprintf(app.upd.banner_buf[:], "Awen %s is ready to install", s.version)
			dot_col = t.online_green
		}
		primary_txt = "Restart to update"
		primary_accent = true
		dismiss_txt = "Later"
	case .Installing:
		msg = fmt.bprintf(app.upd.banner_buf[:], "Installing Awen %s…", s.version)
	case .Installed:
		msg = fmt.bprintf(app.upd.banner_buf[:], "Awen %s installed — will apply on next launch", s.version)
		dismiss_txt = "×"
		dot_col = t.online_green
	case .Relaunching:
		msg = fmt.bprintf(app.upd.banner_buf[:], "Restarting Awen…")
		dot_col = t.online_green
	case .Failed:
		is_err = true
		dot_col = t.danger
		detail := strings.trim_space(s.detail)
		if detail == "" {
			detail = update.error_name(s.error)
		}
		if s.error == .Not_Configured {
			msg = fmt.bprintf(app.upd.banner_buf[:], "Updates not configured: %s", detail)
		} else if len(s.version) > 0 {
			msg = fmt.bprintf(app.upd.banner_buf[:], "Couldn't download Awen %s: %s", s.version, detail)
			primary_txt = "Retry"
		} else {
			msg = fmt.bprintf(app.upd.banner_buf[:], "Couldn't check for updates: %s", detail)
			primary_txt = "Retry"
		}
		dismiss_txt = "×"
	}

	bar_bg := t.accent_soft if t.is_dark else t.bg_active
	if is_err {
		bar_bg = dagda.Color{58, 24, 32, 255} if t.is_dark else dagda.Color{254, 226, 226, 255}
	}
	add_rect(app, c, ID_UPD_BANNER_BG, "updater.banner_bg", {0, top_y, win.width, UPDATE_BANNER_H}, bar_bg)
	add_rect(app, c, ID_UPD_BANNER_DIV, "updater.banner_div", {0, top_y + UPDATE_BANNER_H - 1, win.width, 1}, t.border)

	// Left status dot.
	add_rect(app, c, ID_UPD_BANNER_DOT, "updater.dot", {16, top_y + (UPDATE_BANNER_H - 8) / 2, 8, 8}, dot_col, radius = 4)

	right_x := win.width - 12
	btn_h: f32 = 24
	btn_y := top_y + math.floor((UPDATE_BANNER_H - btn_h) / 2)

	if len(dismiss_txt) > 0 {
		dw: f32 = 26 if dismiss_txt == "×" else max(math.ceil(sdlhost.measure_text(dismiss_txt, 12).width) + 18, 52)
		right_x -= dw
		d_str := fmt.bprintf(app.upd.dismiss_btn_buf[:], "%s", dismiss_txt)
		add_button(app, c, ID_UPD_DISMISS_BTN, "updater.dismiss", d_str, {right_x, btn_y, dw, btn_h}, {
			fill          = {0, 0, 0, 0},
			hover         = t.bg_hover,
			border        = {0, 0, 0, 0},
			text          = t.text_secondary,
			corner_radius = 6,
			font_size     = 13 if dismiss_txt == "×" else 12,
			align         = .Center,
		})
		right_x -= 8
	}

	if len(primary_txt) > 0 {
		pw := max(math.ceil(sdlhost.measure_text(primary_txt, 12).width) + 22, 72)
		right_x -= pw
		p_str := fmt.bprintf(app.upd.primary_btn_buf[:], "%s", primary_txt)
		p_fill := t.accent if primary_accent else t.bg_surface
		p_hover := t.accent_hover if primary_accent else t.bg_hover
		p_border := dagda.Color{0, 0, 0, 0} if primary_accent else t.border
		p_txt := dagda.Color{255, 255, 255, 255} if primary_accent else t.text_primary
		add_button(app, c, ID_UPD_PRIMARY_BTN, "updater.primary", p_str, {right_x, btn_y, pw, btn_h}, {
			fill          = p_fill,
			hover         = p_hover,
			border        = p_border,
			text          = p_txt,
			corner_radius = 6,
			font_size     = 12,
			align         = .Center,
		})
		right_x -= 10
	}

	lbl_x: f32 = 32
	lbl_w := max(right_x - lbl_x, 80)
	add_label(app, c, ID_UPD_BANNER_TXT, "updater.status", msg, {lbl_x, top_y, lbl_w, UPDATE_BANNER_H}, {
		box       = .None,
		color     = t.text_primary,
		font_size = 13,
		align     = .Left,
		valign    = .Middle,
		inset     = 0,
	})

	return top_y + UPDATE_BANNER_H
}

handle_updater_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	if id < ID_UPD_BANNER_BG || id > dagda.Object_Id(7_549) {
		return false
	}
	switch id {
	case ID_MENU_CHECK_UPDATES:
		_ = updater_manual_check(app)
		return true
	case ID_UPD_PRIMARY_BTN:
		s := updater_current_status(app)
		#partial switch s.state {
		case .Available:
			app.upd.banner_dismissed = false
			if app.upd.initialized {
				_ = update.download(&app.upd.updater)
			}
			return true
		case .Downloading:
			if app.upd.initialized {
				update.cancel(&app.upd.updater)
			}
			return true
		case .Ready:
			if app.upd.initialized {
				_ = update.install(&app.upd.updater, relaunch = true)
			}
			return true
		case .Failed:
			if app.upd.initialized {
				can_retry_dl := len(s.version) > 0 && s.error != .Not_Configured && s.error != .Manifest_Expired && s.error != .Bad_Signature
				if can_retry_dl {
					_ = update.download(&app.upd.updater)
				} else {
					_ = updater_manual_check(app)
				}
			}
			return true
		}
		return true
	case ID_UPD_DISMISS_BTN:
		s := updater_current_status(app)
		if (s.state == .Available || s.state == .Ready) && len(s.version) > 0 {
			n := min(len(s.version), len(app.upd.dismissed_ver))
			copy(app.upd.dismissed_ver[:n], s.version[:n])
			app.upd.dismissed_ver_len = n
		}
		app.upd.banner_dismissed = true
		return true
	}
	return false
}
