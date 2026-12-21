#+test
package main

import "core:sync"
import "core:testing"

import "awen:client"
import "awen:protocol"

@(private = "file")
TEST_PNG := [?]u8{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0}

@(test)
test_validate_avatar_file :: proc(t: ^testing.T) {
	mime, err := validate_avatar_file(TEST_PNG[:])
	testing.expect_value(t, err, "")
	testing.expect_value(t, mime, "image/png")

	_, err = validate_avatar_file({0xFF, 0xD8, 0xFF, 0xE0})
	testing.expect_value(t, err, "")

	_, err = validate_avatar_file(transmute([]u8)string("<svg/>"))
	testing.expect_value(t, err, "Profile photos must be PNG, JPEG, WebP or GIF")

	_, err = validate_avatar_file(nil)
	testing.expect_value(t, err, "That file is empty")

	big := make([]u8, MAX_AVATAR_FILE_BYTES + 1)
	defer delete(big)
	copy(big, TEST_PNG[:])
	_, err = validate_avatar_file(big)
	testing.expect_value(t, err, "Profile photos must be 2 MB or smaller")
}

@(test)
test_avatar_cache_loads_then_draws_photo :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app := new(Desktop_App)
	defer free(app)
	client.state_init(&app.client_state)
	defer client.state_destroy(&app.client_state)
	app.jobs = make([dynamic]Net_Job)
	defer {
		for &j in app.jobs {
			if j.str1 != "" { delete(j.str1) }
		}
		delete(app.jobs)
		destroy_attachment_state(app)
	}
	app.theme = awen_dark_theme()

	url := "/v1/workspaces/ws1/avatars/act_a/avt_1"
	append(&app.client_state.actors, protocol.Actor{id = "act_a", display_name = "Ada", avatar_url = url})
	append(&app.client_state.actors, protocol.Actor{id = "act_b", display_name = "Ben"})
	avatar_frame_begin(app)
	testing.expect_value(t, avatar_url_for(app, "act_a"), url)
	testing.expect_value(t, avatar_url_for(app, "act_b"), "")

	// First sight: initials are drawn and one fetch is queued.
	c: Builder_Cursor
	photo := add_avatar_or_rect(app, &c, ID_SIDEBAR_AV_BG_BASE, "sidebar.dm_av", {0, 0, 20, 20}, {1, 2, 3, 255}, 10, url)
	testing.expect(t, !photo)
	testing.expect_value(t, app.elements[0].kind, dagda_kind_rect())
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Fetch_Avatar)
	testing.expect_value(t, app.jobs[0].str1, url)

	// Asking again while it loads doesn't queue a second fetch.
	_ = avatar_image_id(app, url)
	testing.expect_value(t, len(app.jobs), 1)

	// Simulate the worker finishing.
	did := u64(app.jobs[0].num)
	sync.mutex_lock(&app.att_mu)
	for &slot in app.avatars.cache {
		if slot.dagda_id == did {
			slot.bytes = make([]u8, len(TEST_PNG))
			copy(slot.bytes, TEST_PNG[:])
			slot.state = .Ready
		}
	}
	sync.mutex_unlock(&app.att_mu)

	avatar_frame_begin(app)
	found := false
	for i in 0 ..< MAX_AVATAR_IMAGES {
		if app.dagda_images[AVATAR_IMG_SLOT_BASE + i].id == did {
			found = true
		}
	}
	testing.expect(t, found)

	c = {}
	photo = add_avatar_or_rect(app, &c, ID_SIDEBAR_AV_BG_BASE, "sidebar.dm_av", {0, 0, 20, 20}, {1, 2, 3, 255}, 10, url)
	testing.expect(t, photo)
	testing.expect_value(t, app.elements[0].kind, dagda_kind_image())
	testing.expect_value(t, app.graphics[0].image_id, did)
	testing.expect_value(t, app.graphics[0].corner_radius, f32(10))

	// A failed decode falls back to initials.
	sync.mutex_lock(&app.att_mu)
	testing.expect(t, avatar_mark_decoded_locked(app, did, false))
	sync.mutex_unlock(&app.att_mu)
	testing.expect_value(t, avatar_image_id(app, url), u64(0))

	// No picture: plain initials background, no fetch.
	c = {}
	photo = add_avatar_or_rect(app, &c, ID_SIDEBAR_AV_BG_BASE, "sidebar.dm_av", {0, 0, 20, 20}, {1, 2, 3, 255}, 10, "")
	testing.expect(t, !photo)
	testing.expect_value(t, len(app.jobs), 1)
}

@(private = "file")
dagda_kind_rect :: proc() -> type_of(Desktop_App{}.elements[0].kind) {
	return .Rectangle
}

@(private = "file")
dagda_kind_image :: proc() -> type_of(Desktop_App{}.elements[0].kind) {
	return .Image
}
