package main

import "core:strings"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/update"

import "awen:client"
import "awen:protocol"

@(private = "file")
upd_make_test_app :: proc() -> ^Desktop_App {
	app := new(Desktop_App)
	client.state_init(&app.client_state)
	app.jobs = make([dynamic]Net_Job)
	app.search_hits = make([dynamic]protocol.Search_Hit)
	app.timeline_items = make([dynamic]Timeline_Item)
	app.timeline_id_to_idx = make(map[dagda.Object_Id]int)
	app.timeline_row_had_footer = make(map[dagda.Object_Id]bool)
	app.pending_attachments = make([dynamic]Pending_Attachment)
	admin_ext_init(app)
	agents_ui_init(app)
	sync_media_init(app)
	init_schedule_forward_drafts(app)
	init_preferences(app)
	app.drafts_persist_disabled = true
	app.prefs.persist_disabled = true
	init_menus_and_actions(app)
	apply_scheme(app, .Dark)
	init_desktop_field_styles(app)
	register_ui_svg_icons(app)
	app.signed_in = false
	app.composer_dismiss = -1
	app.ac_token_at = -1
	app.hdr.test_win_w = 1280
	app.hdr.test_win_h = 800
	return app
}

@(private = "file")
upd_free_test_app :: proc(app: ^Desktop_App) {
	updater_destroy(app)
	sync_media_destroy(app)
	agents_ui_destroy(app)
	admin_ext_destroy(app)
	destroy_schedule_forward_drafts(app)
	destroy_attachment_state(app)
	delete(app.jobs)
	delete(app.search_hits)
	delete(app.timeline_items)
	delete(app.timeline_id_to_idx)
	delete(app.timeline_row_had_footer)
	client.state_destroy(&app.client_state)
	free(app)
}

@(private = "file")
upd_find_el :: proc(canvas: dagda.Canvas, id: dagda.Object_Id) -> (dagda.Canvas_Element, bool) {
	for el in canvas.elements {
		if el.info.id == id {
			return el, true
		}
	}
	return {}, false
}

@(test)
test_updater_init_config_valid :: proc(t: ^testing.T) {
	app := upd_make_test_app()
	defer upd_free_test_app(app)

	updater_init(app)
	testing.expect(t, app.upd.initialized, "updater should be marked initialized")
	testing.expect_value(t, len(AWEN_UPDATE_PUBLIC_KEY), 64)
	testing.expect(t, strings.has_prefix(AWEN_UPDATE_MANIFEST_URL, "https://"), "manifest URL must be HTTPS")

	s := update.status(&app.upd.updater)
	testing.expect_value(t, s.state, update.State.Idle)
	testing.expect_value(t, s.error, update.Error.None)
	testing.expect_value(t, s.current_version, AWEN_APP_VERSION)
}

@(test)
test_updater_menu_and_palette_registered :: proc(t: ^testing.T) {
	app := upd_make_test_app()
	defer upd_free_test_app(app)

	found_menu := false
	for item in app.app_menu_items {
		if item.info.id == ID_MENU_CHECK_UPDATES {
			found_menu = true
			break
		}
	}
	testing.expect(t, found_menu, "Check for Updates menu item missing from app_menu_items")

	found_action := false
	for act in app.actions {
		if act.name == "awen.check_updates" {
			found_action = true
			break
		}
	}
	testing.expect(t, found_action, "awen.check_updates missing from app.actions")

	found_palette := false
	for p in app.palette_info {
		if p.name == "awen.check_updates" {
			found_palette = true
			break
		}
	}
	testing.expect(t, found_palette, "awen.check_updates missing from app.palette_info")

	found_ctrl := false
	for ctrl in app.action_controls {
		if ctrl.id == ID_MENU_CHECK_UPDATES && ctrl.action == "awen.check_updates" {
			found_ctrl = true
			break
		}
	}
	testing.expect(t, found_ctrl, "ID_MENU_CHECK_UPDATES missing from app.action_controls")
}

@(test)
test_updater_banner_states_and_dismiss :: proc(t: ^testing.T) {
	app := upd_make_test_app()
	defer upd_free_test_app(app)
	app.upd.has_test_status = true

	// 1. Idle: no banner.
	app.upd.test_status = {state = .Idle, current_version = "0.6.1"}
	cv := build_canvas(app)
	_, has_bg := upd_find_el(cv, ID_UPD_BANNER_BG)
	testing.expect(t, !has_bg, "banner should be hidden in Idle")

	// 2. Silent startup network failure: stays quiet.
	app.upd.manual_check = false
	app.upd.test_status = {state = .Failed, error = .Network, detail = "offline"}
	cv = build_canvas(app)
	_, has_bg = upd_find_el(cv, ID_UPD_BANNER_BG)
	testing.expect(t, !has_bg, "silent startup failure should remain hidden")

	// 3. Manual check failure: shows error + Retry + dismiss.
	app.upd.manual_check = true
	cv = build_canvas(app)
	txt, has_txt := upd_find_el(cv, ID_UPD_BANNER_TXT)
	btn, has_btn := upd_find_el(cv, ID_UPD_PRIMARY_BTN)
	testing.expect(t, has_txt && strings.contains(txt.text, "offline"), "manual failure banner should show error detail")
	testing.expect(t, has_btn && btn.text == "Retry", "manual failure banner should show Retry button")

	// Dismiss hides the error banner.
	testing.expect(t, on_handle(app, ID_UPD_DISMISS_BTN, .Activate))
	cv = build_canvas(app)
	_, has_bg = upd_find_el(cv, ID_UPD_BANNER_BG)
	testing.expect(t, !has_bg, "dismissed error banner should stay hidden")

	// 4. Available update: shows Update + dismiss; dismissing hides this version only.
	app.upd.banner_dismissed = false
	app.upd.manual_check = false
	app.upd.test_status = {state = .Available, version = "0.6.2", current_version = "0.6.1"}
	cv = build_canvas(app)
	txt, has_txt = upd_find_el(cv, ID_UPD_BANNER_TXT)
	btn, has_btn = upd_find_el(cv, ID_UPD_PRIMARY_BTN)
	testing.expect(t, has_txt && strings.contains(txt.text, "0.6.2"), "available banner should show offered version")
	testing.expect(t, has_btn && btn.text == "Update", "available banner should show Update CTA")

	testing.expect(t, on_handle(app, ID_UPD_DISMISS_BTN, .Activate))
	cv = build_canvas(app)
	_, has_bg = upd_find_el(cv, ID_UPD_BANNER_BG)
	testing.expect(t, !has_bg, "dismissed version 0.6.2 should stay hidden")

	// Newer version 0.7.0 re-appears even though 0.6.2 was dismissed.
	app.upd.test_status = {state = .Available, version = "0.7.0", current_version = "0.6.1"}
	cv = build_canvas(app)
	txt, has_txt = upd_find_el(cv, ID_UPD_BANNER_TXT)
	testing.expect(t, has_txt && strings.contains(txt.text, "0.7.0"), "newer version 0.7.0 should surface again")

	// 5. Downloading shows progress % and Cancel button (no dismiss).
	app.upd.test_status = {state = .Downloading, version = "0.7.0", downloaded = 45, total = 100}
	cv = build_canvas(app)
	txt, has_txt = upd_find_el(cv, ID_UPD_BANNER_TXT)
	btn, has_btn = upd_find_el(cv, ID_UPD_PRIMARY_BTN)
	_, has_dis := upd_find_el(cv, ID_UPD_DISMISS_BTN)
	testing.expect(t, has_txt && strings.contains(txt.text, "45%"), "downloading banner should show percentage")
	testing.expect(t, has_btn && btn.text == "Cancel", "downloading banner should show Cancel")
	testing.expect(t, !has_dis, "downloading banner should not show dismiss button")

	// 6. Ready shows Restart to update + Later.
	app.upd.test_status = {state = .Ready, version = "0.7.0"}
	cv = build_canvas(app)
	btn, has_btn = upd_find_el(cv, ID_UPD_PRIMARY_BTN)
	dis, has_dis_ready := upd_find_el(cv, ID_UPD_DISMISS_BTN)
	testing.expect(t, has_btn && btn.text == "Restart to update", "ready banner should show Restart to update")
	testing.expect(t, has_dis_ready && dis.text == "Later", "ready banner should show Later")

	// 7. Manual up-to-date check shows confirmation + dismiss.
	app.upd.manual_check = true
	app.upd.banner_dismissed = false
	app.upd.test_status = {state = .Up_To_Date, current_version = "0.6.1"}
	cv = build_canvas(app)
	txt, has_txt = upd_find_el(cv, ID_UPD_BANNER_TXT)
	testing.expect(t, has_txt && strings.contains(txt.text, "up to date"), "manual up-to-date banner should show confirmation")
}
