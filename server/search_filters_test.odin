#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

import "awen:protocol"

@(test)
test_parse_search_query_operators_and_dates :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. All 6 operators + free text, mixed casing, @ and # prefixes.
	q1 := parse_search_query(
		"FROM:@Alice in:#Engineering has:file has:link after:2026-01-15 before:2026-03-01 deploy plan",
	)
	testing.expect_value(t, q1.from_handle, "alice")
	testing.expect_value(t, q1.in_channel, "engineering")
	testing.expect_value(t, q1.has_file, true)
	testing.expect_value(t, q1.has_link, true)
	testing.expect_value(t, q1.has_after, true)
	testing.expect_value(t, q1.after_unix, i64(1768435200)) // 2026-01-15 00:00:00 UTC
	testing.expect_value(t, q1.has_before, true)
	testing.expect_value(t, q1.before_unix, i64(1772323200)) // 2026-03-01 00:00:00 UTC
	testing.expect_value(t, q1.text, "deploy plan")
	testing.expect(t, search_query_has_filters(q1))
	testing.expect(t, !search_query_is_empty(q1))

	// 2. Without @ / # prefixes + `has:attachment` alias + filter-only (empty free text).
	q2 := parse_search_query("from:Bob in:General has:attachment")
	testing.expect_value(t, q2.from_handle, "bob")
	testing.expect_value(t, q2.in_channel, "general")
	testing.expect_value(t, q2.has_file, true)
	testing.expect_value(t, q2.has_link, false)
	testing.expect_value(t, q2.text, "")
	testing.expect(t, search_query_has_filters(q2))
	testing.expect(t, !search_query_is_empty(q2))

	// 3. Filter-only query `has:file in:#general`.
	q3 := parse_search_query("has:file in:#general")
	testing.expect_value(t, q3.has_file, true)
	testing.expect_value(t, q3.in_channel, "general")
	testing.expect_value(t, q3.text, "")
	testing.expect(t, !search_query_is_empty(q3))

	// 4. Date parsing boundary & leap-year validation.
	ts_epoch, ok_epoch := parse_search_date_utc("1970-01-01")
	testing.expect(t, ok_epoch)
	testing.expect_value(t, ts_epoch, i64(0))

	ts_y2k, ok_y2k := parse_search_date_utc("2000-01-01")
	testing.expect(t, ok_y2k)
	testing.expect_value(t, ts_y2k, i64(946684800))

	ts_leap, ok_leap := parse_search_date_utc("2024-02-29")
	testing.expect(t, ok_leap)
	testing.expect_value(t, ts_leap, i64(1709164800))

	_, ok_non_leap := parse_search_date_utc("2026-02-29")
	testing.expect(t, !ok_non_leap, "2026 is not a leap year")

	_, ok_bad_month := parse_search_date_utc("2026-13-01")
	testing.expect(t, !ok_bad_month)

	_, ok_bad_fmt := parse_search_date_utc("2026-1-5")
	testing.expect(t, !ok_bad_fmt)

	// 5. URLs and unknown key:value tokens remain free text, invalid date remains free text.
	q5 := parse_search_query("check https://awen.chat/docs before:not-a-date foo:bar")
	testing.expect_value(t, q5.has_before, false)
	testing.expect_value(t, q5.text, "check https://awen.chat/docs before:not-a-date foo:bar")

	// 6. Empty / incomplete stubs don't crash and produce empty query.
	q6 := parse_search_query("   from:@  in:#  after:  before:  has:  ")
	testing.expect(t, search_query_is_empty(q6))
	testing.expect_value(t, q6.text, "")
}

@(private)
search_test_call :: proc(
	t: ^testing.T,
	port: int,
	ws_id: string,
	token: string,
	raw_query: string,
) -> []protocol.Search_Hit {
	// URL-encode spaces, colons, @, # for query string.
	b := strings.builder_make(0, len(raw_query) * 2, context.temp_allocator)
	for i := 0; i < len(raw_query); i += 1 {
		c := raw_query[i]
		switch c {
		case ' ':
			strings.write_byte(&b, '+')
		case ':':
			strings.write_string(&b, "%3A")
		case '@':
			strings.write_string(&b, "%40")
		case '#':
			strings.write_string(&b, "%23")
		case:
			strings.write_byte(&b, c)
		}
	}
	path := fmt.tprintf("/v1/workspaces/%s/search?q=%s", ws_id, strings.to_string(b))
	st, body, ok := test_http_call(port, "GET", path, token, "")
	testing.expect(t, ok, "search HTTP request should succeed")
	testing.expect_value(t, st, 200)

	Resp :: struct {
		hits: []protocol.Search_Hit `json:"hits"`,
	}
	r: Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &r, allocator = context.temp_allocator) == nil)
	return r.hits
}

@(test)
test_search_structured_filters_http_e2e :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(
		srv,
		Config{
			host                 = "127.0.0.1",
			port                 = 0,
			livekit_url          = "ws://localhost:7880",
			livekit_api_key      = "awen_test_key",
			livekit_api_secret   = "awen_test_secret_32_bytes_minimum!!",
			disable_unfurl_fetch = true,
		},
	)
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port
	testing.expect(t, port > 0)

	// 1. Bootstrap workspace with human owner @ryan (#general is created automatically).
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"filterco","workspace_name":"Filter Co","handle":"ryan","display_name":"Ryan"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	// 2. Spawn agent @scout.
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"scout","display_name":"Scout Agent"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	// Add @scout as an explicit member of #general so it can post transcripts in #general Syncs.
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, agent.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// 3. Create public channel #engineering.
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"name":"engineering","kind":"public","topic":"Systems"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	eng_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &eng_ch, allocator = context.temp_allocator) == nil)

	// 4. Upload attachment in #engineering as @scout and attach to a message.
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/uploads", eng_ch.id),
		agent.token,
		`{"filename":"architecture.pdf","mime_type":"application/pdf","byte_size":4096}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	up: Upload_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &up, allocator = context.temp_allocator) == nil)

	Msg_Req :: struct {
		body:           string   `json:"body"`,
		attachment_ids: []string `json:"attachment_ids,omitempty"`,
	}

	// Message A: @ryan in #general, plain text (backdated to 2025-06-15 12:00:00 UTC).
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"Quarterly planning notes for release"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	msg_plain: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &msg_plain, allocator = context.temp_allocator) == nil)

	// Message B: @ryan in #general, contains https:// link (dated 2026-01-15 00:00:00 UTC exact boundary!).
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"Read the release docs at https://awen.chat/docs/search"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	msg_link: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &msg_link, allocator = context.temp_allocator) == nil)

	// Message C: @scout in #engineering, has attachment (dated 2026-03-10 12:00:00 UTC).
	m_file_req, _ := json.marshal(
		Msg_Req{body = "Updated architecture release spec", attachment_ids = {up.attachment.id}},
		allocator = context.temp_allocator,
	)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", eng_ch.id),
		agent.token,
		string(m_file_req),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	msg_file: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &msg_file, allocator = context.temp_allocator) == nil)

	// Message D: @scout in #engineering, no http:// in body but has an unfurl (dated 2026-03-11 08:00:00 UTC).
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", eng_ch.id),
		agent.token,
		`{"body":"Shared preview card for dashboard"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	msg_unfurl: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &msg_unfurl, allocator = context.temp_allocator) == nil)

	// Jam transcript in #general spoken by @scout (dated 2026-03-12 09:00:00 UTC).
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", boot.channel.id),
		boot.token,
		`{"title":"Release Standup"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}
	jam_res: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jam_res, allocator = context.temp_allocator) == nil)

	Tr_Req :: struct {
		speaker_actor_id: string `json:"speaker_actor_id"`,
		speaker_label:    string `json:"speaker_label"`,
		text:             string `json:"text"`,
		start_ms:         i64    `json:"start_ms"`,
		end_ms:           i64    `json:"end_ms"`,
		is_final:         bool   `json:"is_final"`,
	}
	tr_bytes, _ := json.marshal(
		Tr_Req{
			speaker_actor_id = agent.actor.id,
			speaker_label    = "Scout Agent",
			text             = "Voice release checklist approved",
			start_ms         = 1000,
			end_ms           = 3000,
			is_final         = true,
		},
		allocator = context.temp_allocator,
	)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_res.jam.id),
		agent.token,
		string(tr_bytes),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	// Set deterministic UTC timestamps & attach unfurl to msg_unfurl directly on the in-memory store.
	ts_2025_06_15_noon :: i64(1749988800) // 2025-06-15 12:00:00 UTC
	ts_2026_01_15_zero :: i64(1768435200) // 2026-01-15 00:00:00 UTC (exact midnight boundary)
	ts_2026_03_10_noon :: i64(1773144000) // 2026-03-10 12:00:00 UTC
	ts_2026_03_11_0800 :: i64(1773216000) // 2026-03-11 08:00:00 UTC
	ts_2026_03_12_0900 :: i64(1773306000) // 2026-03-12 09:00:00 UTC

	{
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)

		m1 := srv.store.messages[msg_plain.id]
		m1.created_at = ts_2025_06_15_noon
		srv.store.messages[msg_plain.id] = m1

		m2 := srv.store.messages[msg_link.id]
		m2.created_at = ts_2026_01_15_zero
		srv.store.messages[msg_link.id] = m2

		m3 := srv.store.messages[msg_file.id]
		m3.created_at = ts_2026_03_10_noon
		srv.store.messages[msg_file.id] = m3

		m4 := srv.store.messages[msg_unfurl.id]
		m4.created_at = ts_2026_03_11_0800
		srv.store.messages[msg_unfurl.id] = m4

		ulist := make([dynamic]protocol.Link_Unfurl)
		append(&ulist, protocol.Link_Unfurl{url = "https://dash.awen.chat", title = "Dashboard"})
		srv.store.unfurls[msg_unfurl.id] = ulist

		if len(srv.store.jam_transcripts) > 0 {
			srv.store.jam_transcripts[len(srv.store.jam_transcripts) - 1].created_at = ts_2026_03_12_0900
		}
	}

	// Test A: `from:@scout` (filter-only) matches scout's 2 messages + 1 jam transcript.
	hits := search_test_call(t, port, boot.workspace.id, boot.token, "from:@scout")
	testing.expect_value(t, len(hits), 3)

	// Test B: `from:RYAN release` (case-insensitive handle without @ + free text).
	hits = search_test_call(t, port, boot.workspace.id, boot.token, "from:RYAN release")
	testing.expect_value(t, len(hits), 2)
	for h in hits {
		testing.expect_value(t, h.actor_id, boot.actor.id)
	}

	// Test C: `in:#engineering` (filter-only) matches only messages in #engineering.
	hits = search_test_call(t, port, boot.workspace.id, boot.token, "in:#engineering")
	testing.expect_value(t, len(hits), 2)
	for h in hits {
		testing.expect_value(t, h.channel_id, eng_ch.id)
	}

	// Test D: `in:General release` (case-insensitive channel without # + free text -> 2 msgs + 1 jam transcript).
	hits = search_test_call(t, port, boot.workspace.id, boot.token, "in:General release")
	testing.expect_value(t, len(hits), 3)
	for h in hits {
		testing.expect_value(t, h.channel_id, boot.channel.id)
	}

	// Test E: `has:file` (filter-only) returns only msg_file (and no jam transcripts).
	hits = search_test_call(t, port, boot.workspace.id, boot.token, "has:file")
	testing.expect_value(t, len(hits), 1)
	testing.expect_value(t, hits[0].id, msg_file.id)

	// Test F: `has:attachment in:#engineering` vs `has:file in:#general` (combined filter-only).
	hits = search_test_call(t, port, boot.workspace.id, boot.token, "has:attachment in:#engineering")
	testing.expect_value(t, len(hits), 1)
	testing.expect_value(t, hits[0].id, msg_file.id)

	hits = search_test_call(t, port, boot.workspace.id, boot.token, "has:file in:#general")
	testing.expect_value(t, len(hits), 0)

	// Test G: `has:link` (filter-only) matches both body URL (msg_link) and unfurl (msg_unfurl).
	hits = search_test_call(t, port, boot.workspace.id, boot.token, "has:link")
	testing.expect_value(t, len(hits), 2)
	found_link := false
	found_unfurl := false
	for h in hits {
		if h.id == msg_link.id {
			found_link = true
		}
		if h.id == msg_unfurl.id {
			found_unfurl = true
		}
	}
	testing.expect(t, found_link, "has:link must match message with https:// URL in body")
	testing.expect(t, found_unfurl, "has:link must match message with unfurls")

	// Test H: `before:2026-01-15` is STRICTLY before 2026-01-15 00:00:00 UTC (excludes msg_link at exact midnight, includes msg_plain).
	hits = search_test_call(t, port, boot.workspace.id, boot.token, "before:2026-01-15")
	testing.expect_value(t, len(hits), 1)
	testing.expect_value(t, hits[0].id, msg_plain.id)

	// Test I: `after:2026-01-15 before:2026-03-11` is inclusive of 2026-01-15 00:00:00 UTC and exclusive of 2026-03-11 00:00:00 UTC.
	// Should match msg_link (2026-01-15 00:00:00) and msg_file (2026-03-10 12:00:00), NOT msg_unfurl or transcript!
	hits = search_test_call(t, port, boot.workspace.id, boot.token, "after:2026-01-15 before:2026-03-11")
	testing.expect_value(t, len(hits), 2)
	found_m2 := false
	found_m3 := false
	for h in hits {
		if h.id == msg_link.id {
			found_m2 = true
		}
		if h.id == msg_file.id {
			found_m3 = true
		}
	}
	testing.expect(t, found_m2, "after: must be inclusive of exact UTC midnight")
	testing.expect(t, found_m3, "date window must include msg_file")

	// Test J: Full combined structured query + free text.
	hits = search_test_call(
		t,
		port,
		boot.workspace.id,
		boot.token,
		"from:@scout in:#engineering has:file after:2026-03-01 before:2026-04-01 architecture",
	)
	testing.expect_value(t, len(hits), 1)
	testing.expect_value(t, hits[0].id, msg_file.id)

	// Test K: `from:@scout` + `after:2026-03-12` matches only the jam transcript!
	hits = search_test_call(t, port, boot.workspace.id, boot.token, "from:@scout after:2026-03-12")
	testing.expect_value(t, len(hits), 1)
	testing.expect_value(t, hits[0].source, "jam_transcript")
}
