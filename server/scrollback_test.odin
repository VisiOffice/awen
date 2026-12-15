#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:testing"

import "awen:protocol"

@(test)
test_scrollback_pagination_and_around_seq :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(
		srv,
		Config{
			host = "127.0.0.1",
			port = 0,
		},
	)
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port
	testing.expect(t, port > 0, "ephemeral port should be assigned")

	// Bootstrap workspace and default #general channel
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"scrolltest","workspace_name":"Scroll Test","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	// Post 15 top-level messages
	Post_Msg_Req :: struct {
		body:                 string `json:"body"`,
		thread_root_id:       string `json:"thread_root_id,omitempty"`,
		also_send_to_channel: bool   `json:"also_send_to_channel,omitempty"`,
	}
	posted := make([dynamic]protocol.Message, context.temp_allocator)
	for i := 1; i <= 15; i += 1 {
		req_bytes, _ := json.marshal(
			Post_Msg_Req{body = fmt.tprintf("Message #%d", i)},
			allocator = context.temp_allocator,
		)
		st, body, ok = test_http_call(
			port,
			"POST",
			fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
			boot.token,
			string(req_bytes),
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		m: protocol.Message
		testing.expect(t, json.unmarshal(transmute([]byte)body, &m, allocator = context.temp_allocator) == nil)
		append(&posted, m)
	}
	testing.expect_value(t, len(posted), 15)

	// Also post a quiet thread reply on message #8 to ensure it stays out of main timeline & around_seq
	quiet_bytes, _ := json.marshal(
		Post_Msg_Req{body = "Quiet reply", thread_root_id = posted[7].id, also_send_to_channel = false},
		allocator = context.temp_allocator,
	)
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		string(quiet_bytes),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	Page_Resp :: struct {
		messages: []protocol.Message `json:"messages"`,
		has_more: bool               `json:"has_more"`,
	}

	// 1. Latest page: limit=5 -> messages #11..#15, has_more: true
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/messages?limit=5", boot.channel.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	p1: Page_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &p1, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(p1.messages), 5)
	testing.expect_value(t, p1.has_more, true)
	testing.expect_value(t, p1.messages[0].id, posted[10].id)
	testing.expect_value(t, p1.messages[4].id, posted[14].id)
	for i := 1; i < len(p1.messages); i += 1 {
		testing.expect(t, p1.messages[i - 1].seq < p1.messages[i].seq, "page 1 must be sorted ascending by seq")
	}

	// 2. Paginate backward with before_seq = oldest of page 1 -> messages #6..#10, has_more: true
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/messages?limit=5&before_seq=%d", boot.channel.id, p1.messages[0].seq),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	p2: Page_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &p2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(p2.messages), 5)
	testing.expect_value(t, p2.has_more, true)
	testing.expect_value(t, p2.messages[0].id, posted[5].id)
	testing.expect_value(t, p2.messages[4].id, posted[9].id)
	testing.expect(t, p2.messages[4].seq < p1.messages[0].seq, "page 2 must strictly precede page 1")

	// 3. Paginate backward again -> messages #1..#5, has_more: false
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/messages?limit=5&before_seq=%d", boot.channel.id, p2.messages[0].seq),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	p3: Page_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &p3, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(p3.messages), 5)
	testing.expect_value(t, p3.has_more, false)
	testing.expect_value(t, p3.messages[0].id, posted[0].id)
	testing.expect_value(t, p3.messages[4].id, posted[4].id)
	testing.expect(t, p3.messages[4].seq < p2.messages[0].seq, "page 3 must strictly precede page 2")

	// 4. around_seq centered on middle message #8 (posted[7]), limit=5 -> messages #6..#10, has_more: true
	mid_seq := posted[7].seq
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/messages?around_seq=%d&limit=5", boot.channel.id, mid_seq),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	around_mid: Page_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &around_mid, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(around_mid.messages), 5)
	testing.expect_value(t, around_mid.has_more, true)
	testing.expect_value(t, around_mid.messages[0].id, posted[5].id)
	testing.expect_value(t, around_mid.messages[2].id, posted[7].id)
	testing.expect_value(t, around_mid.messages[4].id, posted[9].id)
	for i := 1; i < len(around_mid.messages); i += 1 {
		testing.expect(t, around_mid.messages[i - 1].seq < around_mid.messages[i].seq, "around_seq must be sorted ascending")
	}

	// 5. around_seq near start (message #1) -> messages #1..#5, has_more: false
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/messages?around_seq=%d&limit=5", boot.channel.id, posted[0].seq),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	around_start: Page_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &around_start, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(around_start.messages), 5)
	testing.expect_value(t, around_start.has_more, false)
	testing.expect_value(t, around_start.messages[0].id, posted[0].id)
	testing.expect_value(t, around_start.messages[4].id, posted[4].id)

	// 6. around_seq near end (message #15) -> messages #11..#15, has_more: true
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/messages?around_seq=%d&limit=5", boot.channel.id, posted[14].seq),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	around_end: Page_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &around_end, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(around_end.messages), 5)
	testing.expect_value(t, around_end.has_more, true)
	testing.expect_value(t, around_end.messages[0].id, posted[10].id)
	testing.expect_value(t, around_end.messages[4].id, posted[14].id)
}
