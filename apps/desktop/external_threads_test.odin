#+test
package main

import "core:strings"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

@(private = "file")
ext_find_el :: proc(els: []dagda.Canvas_Element, id: dagda.Object_Id) -> (dagda.Canvas_Element, bool) {
	for el in els {
		if el.info.id == id {
			return el, true
		}
	}
	return {}, false
}

@(test)
test_desktop_external_thread_ui_and_internal_note_mode :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app := new(Desktop_App)
	defer {
		client.state_destroy(&app.client_state)
		delete(app.jobs)
		delete(app.search_hits)
		delete(app.timeline_items)
		delete(app.timeline_id_to_idx)
		delete(app.timeline_row_had_footer)
		delete(app.pending_attachments)
		admin_ext_destroy(app)
		destroy_schedule_forward_drafts(app)
		free(app)
	}

	client.state_init(&app.client_state)
	app.jobs = make([dynamic]Net_Job)
	app.search_hits = make([dynamic]protocol.Search_Hit)
	app.timeline_items = make([dynamic]Timeline_Item)
	app.timeline_id_to_idx = make(map[dagda.Object_Id]int)
	app.timeline_row_had_footer = make(map[dagda.Object_Id]bool)
	app.pending_attachments = make([dynamic]Pending_Attachment)
	admin_ext_init(app)
	init_schedule_forward_drafts(app)
	init_preferences(app)
	app.drafts_persist_disabled = true
	app.prefs.persist_disabled = true
	init_menus_and_actions(app)
	apply_scheme(app, .Dark)
	app.placeholders[3] = {id = ID_THREAD_FIELD, text = "Reply in thread…"}

	app.signed_in = true
	app.client_state.has_me = true
	app.client_state.me = {id = "u1", workspace_id = "ws1", kind = "human", handle = "ryan", display_name = "Ryan", status = "active"}
	append(&app.client_state.workspaces, protocol.Workspace{id = "ws1", slug = "acme", name = "Acme"})
	append(&app.client_state.actors, app.client_state.me)
	append(&app.client_state.actors, protocol.Actor{id = "ag1", workspace_id = "ws1", kind = "agent", handle = "bridge", display_name = "Chat Bridge", status = "active"})
	append(&app.client_state.channels, protocol.Channel{id = "ch1", workspace_id = "ws1", kind = "public", name = "support"})
	app.client_state.active_channel_id = "ch1"
	app.client_state.active_thread_root_id = "m_ext"
	app.right_panel = .Thread

	msgs := make([dynamic]protocol.Message)
	append(&msgs, protocol.Message{
		id           = "m_ext",
		seq          = 1,
		workspace_id = "ws1",
		channel_id   = "ch1",
		author_id    = "ag1",
		body         = "Visitor needs billing help",
		created_at   = 100,
		external_thread = protocol.External_Thread{
			app     = "chat",
			channel = "web",
			label   = "Chat visitor",
			state   = "waiting",
			url     = "https://chat.visioffice.app/c/42",
		},
	})
	app.client_state.messages_by_channel["ch1"] = msgs

	replies := make([dynamic]protocol.Message)
	append(&replies, protocol.Message{
		id             = "m_note",
		seq            = 2,
		workspace_id   = "ws1",
		channel_id     = "ch1",
		thread_root_id = "m_ext",
		author_id      = "u1",
		body           = "Internal billing check",
		internal       = true,
		created_at     = 101,
	})
	app.client_state.thread_messages_by_root["m_ext"] = replies

	// 1. Build canvas in Reply mode -> external root badge, sticky banner, segmented mode toggle, and internal note stripe present!
	c1 := build_canvas(app)
	badge_el, has_badge := ext_find_el(c1.elements, ID_EXT_ROOT_BADGE_TXT)
	testing.expect(t, has_badge, "external root badge should render in Thread panel")
	testing.expect(t, strings.contains(badge_el.text, "Waiting"))
	testing.expect(t, strings.contains(badge_el.text, "Chat visitor"))

	banner_el, has_banner := ext_find_el(c1.elements, ID_EXT_BANNER_TXT)
	testing.expect(t, has_banner, "sticky external banner should render above thread composer")
	testing.expect(t, strings.contains(banner_el.text, "replies are sent to visitor"))

	_, has_reply_btn := ext_find_el(c1.elements, ID_EXT_MODE_REPLY_BTN)
	_, has_note_btn := ext_find_el(c1.elements, ID_EXT_MODE_NOTE_BTN)
	testing.expect(t, has_reply_btn && has_note_btn, "segmented Reply/Internal note toggle should render")

	_, has_stripe := ext_find_el(c1.elements, ID_EXT_NOTE_STRIPE_BASE)
	testing.expect(t, has_stripe, "internal note reply should render with distinct accent stripe")

	// 2. Typing "// " auto-switches into Internal note mode; the prefix stays in the draft
	// so a restored draft is still sent as a note.
	testing.expect(t, on_text_commit(app, ID_THREAD_FIELD, "// Check invoice #9"))
	testing.expect(t, app.ext_ui.thread_internal_mode, "// prefix should toggle internal note mode")
	testing.expect_value(t, app.thread_text, "// Check invoice #9")

	// 3. Rebuild canvas in Internal note mode -> banner says internal note & broadcast toggle hidden
	c2 := build_canvas(app)
	banner2, has_b2 := ext_find_el(c2.elements, ID_EXT_BANNER_TXT)
	testing.expect(t, has_b2)
	testing.expect(t, strings.contains(banner2.text, "Internal note"))
	_, has_bcast := ext_find_el(c2.elements, ID_THREAD_BROADCAST)
	testing.expect(t, !has_bcast, "Also send to channel toggle must be hidden in internal note mode")

	// 4. Submitting enqueues Send_Thread_Reply with flag=false (not broadcast) and flag2=true (internal)
	testing.expect(t, on_handle(app, ID_THREAD_SEND, .Activate))
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Send_Thread_Reply)
	testing.expect_value(t, app.jobs[0].str3, "Check invoice #9")
	testing.expect_value(t, app.jobs[0].flag, false)
	testing.expect_value(t, app.jobs[0].flag2, true)
	delete(app.jobs[0].str1)
	delete(app.jobs[0].str2)
	delete(app.jobs[0].str3)
	clear(&app.jobs)

	// 5. Clicking Reply button switches back to external reply mode; //prefix on send still resolves to internal note
	testing.expect(t, on_handle(app, ID_EXT_MODE_REPLY_BTN, .Activate))
	testing.expect(t, !app.ext_ui.thread_internal_mode)
	body_clean, is_int := resolve_thread_internal_send("//quick private note", true, false)
	testing.expect_value(t, body_clean, "quick private note")
	testing.expect_value(t, is_int, true)
}
