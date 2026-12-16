#+test
package main

import "core:strings"
import "core:testing"

import "awen:protocol"

@(test)
test_mime_and_format_helpers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	testing.expect_value(t, mime_type_from_filename("photo.PNG"), "image/png")
	testing.expect_value(t, mime_type_from_filename("shot.jpg"), "image/jpeg")
	testing.expect_value(t, mime_type_from_filename("shot.JPEG"), "image/jpeg")
	testing.expect_value(t, mime_type_from_filename("anim.webp"), "image/webp")
	testing.expect_value(t, mime_type_from_filename("cat.gif"), "image/gif")
	testing.expect_value(t, mime_type_from_filename("spec.pdf"), "application/pdf")
	testing.expect_value(t, mime_type_from_filename("notes.txt"), "text/plain")
	testing.expect_value(t, mime_type_from_filename("README.md"), "text/markdown")
	testing.expect_value(t, mime_type_from_filename("config.json"), "application/json")
	testing.expect_value(t, mime_type_from_filename("archive.bin"), "application/octet-stream")

	testing.expect(t, is_image_mime("image/png"))
	testing.expect(t, is_image_mime("image/jpeg"))
	testing.expect(t, is_image_mime("image/webp"))
	testing.expect(t, is_image_mime("image/gif"))
	testing.expect(t, !is_image_mime("application/pdf"))

	buf: [32]u8
	testing.expect_value(t, format_byte_size(buf[:], 512), "512 B")
	testing.expect_value(t, format_byte_size(buf[:], 2048), "2.0 KB")
	testing.expect_value(t, format_byte_size(buf[:], 1_572_864), "1.5 MB")
}

@(test)
test_peek_image_dimensions :: proc(t: ^testing.T) {
	// Minimal 24-byte PNG signature + IHDR for 640x480
	png := [24]u8{
		0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A,
		0x00, 0x00, 0x00, 0x0D,
		'I', 'H', 'D', 'R',
		0x00, 0x00, 0x02, 0x80, // 640
		0x00, 0x00, 0x01, 0xE0, // 480
	}
	pw, ph, pok := peek_image_dimensions(png[:])
	testing.expect(t, pok)
	testing.expect_value(t, pw, i32(640))
	testing.expect_value(t, ph, i32(480))

	// Minimal 10-byte GIF89a header for 320x200
	gif := [10]u8{'G', 'I', 'F', '8', '9', 'a', 0x40, 0x01, 0xC8, 0x00}
	gw, gh, gok := peek_image_dimensions(gif[:])
	testing.expect(t, gok)
	testing.expect_value(t, gw, i32(320))
	testing.expect_value(t, gh, i32(200))

	// Invalid / truncated buffer must safely return false
	bad := [4]u8{1, 2, 3, 4}
	_, _, bok := peek_image_dimensions(bad[:])
	testing.expect(t, !bok)
}

@(test)
test_preview_sizing_and_pending_attachments :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app := new(Desktop_App)
	defer {
		destroy_attachment_state(app)
		free(app)
	}
	app.pending_attachments = make([dynamic]Pending_Attachment)

	// Wide 1600x800 image clamps to 320x160 preserving 2:1 aspect ratio
	wide_att := protocol.Attachment{id = "att_w", mime_type = "image/png", width = 1600, height = 800}
	ww, wh := att_preview_size(app, wide_att, 500)
	testing.expect_value(t, ww, f32(320))
	testing.expect_value(t, wh, f32(160))

	// Tall 400x1000 image clamps to 80x200 preserving 2:5 aspect ratio
	tall_att := protocol.Attachment{id = "att_t", mime_type = "image/jpeg", width = 400, height = 1000}
	tw, th := att_preview_size(app, tall_att, 500)
	testing.expect_value(t, tw, f32(80))
	testing.expect_value(t, th, f32(200))

	// Non-image PDF uses fixed chip height
	pdf_att := protocol.Attachment{id = "att_p", mime_type = "application/pdf", filename = "spec.pdf"}
	_, ph := att_preview_size(app, pdf_att, 500)
	testing.expect_value(t, ph, ATT_CHIP_H)

	// Measure total height for 2 attachments (1 wide image + 1 pdf chip)
	total_h := measure_attachments_height(app, {wide_att, pdf_att}, 500)
	testing.expect_value(t, total_h, ATT_GAP + 160 + ATT_GAP + ATT_CHIP_H + 4)

	// Pending attachment queue, channel scoping, remove, and take
	append(&app.pending_attachments, Pending_Attachment{
		id         = strings.clone("att_1"),
		channel_id = strings.clone("ch_a"),
		filename   = strings.clone("a.png"),
		mime_type  = strings.clone("image/png"),
	})
	append(&app.pending_attachments, Pending_Attachment{
		id         = strings.clone("att_2"),
		channel_id = strings.clone("ch_a"),
		filename   = strings.clone("b.pdf"),
		mime_type  = strings.clone("application/pdf"),
	})
	append(&app.pending_attachments, Pending_Attachment{
		id         = strings.clone("att_3"),
		channel_id = strings.clone("ch_b"),
		filename   = strings.clone("c.txt"),
		mime_type  = strings.clone("text/plain"),
	})
	testing.expect_value(t, pending_attachments_count_for_channel(app, "ch_a"), 2)
	testing.expect_value(t, pending_attachments_count_for_channel(app, "ch_b"), 1)

	testing.expect(t, remove_pending_attachment_at(app, "ch_a", 0))
	testing.expect_value(t, pending_attachments_count_for_channel(app, "ch_a"), 1)

	ids, count := take_pending_attachment_ids(app, "ch_a")
	testing.expect_value(t, count, 1)
	testing.expect_value(t, ids[0], "att_2")
	testing.expect_value(t, pending_attachments_count_for_channel(app, "ch_a"), 0)
	testing.expect_value(t, pending_attachments_count_for_channel(app, "ch_b"), 1)
}
