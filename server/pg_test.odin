#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

import "awen:pq"
import "awen:protocol"

// Postgres tests share one database and each resets it (TRUNCATE + migrations) at
// startup. Run in parallel they deadlock, so every Postgres test holds this lock for
// its whole run. Call `pg_test_lock()` first thing; it releases when the test returns.
@(private = "file")
pg_test_mutex: sync.Mutex

@(deferred_none = pg_test_unlock)
pg_test_lock :: proc() {
	sync.mutex_lock(&pg_test_mutex)
}

pg_test_unlock :: proc() {
	sync.mutex_unlock(&pg_test_mutex)
}

@(test)
test_postgres_persistence_restart_and_fts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	pg_test_lock()
	db_url, has_db := os.lookup_env("AWEN_TEST_DATABASE_URL", context.temp_allocator)
	if !has_db || db_url == "" {
		db_url, has_db = os.lookup_env("AWEN_DATABASE_URL", context.temp_allocator)
	}
	if !has_db || db_url == "" {
		// Skip cleanly when no Postgres URL is provided.
		return
	}

	// Ensure clean slate before test run.
	{
		conn, cerr := pq.connect(db_url)
		testing.expect_value(t, cerr, "")
		defer pq.close(conn)
		testing.expect_value(t, pg_run_migrations(conn), "")
		testing.expect_value(t, pq.exec_sql(conn, "TRUNCATE TABLE workspaces CASCADE"), "")
	}

	boot: Bootstrap_Result
	agent: Agent_Result
	priv_ch: protocol.Channel
	root_msg: protocol.Message
	jam_id: string
	last_seq_before_restart: i64

	// --- PHASE 1: Boot Server #1, write data across all core tables, then shut down ---
	{
		srv1 := new(Server)
		defer free(srv1)
		err := server_init(srv1, Config{host = "127.0.0.1", port = 0, database_url = db_url})
		testing.expect_value(t, err, "")
		server_start_async(srv1)
		defer server_stop(srv1)

		p := srv1.bound_port
		st: int
		body: string
		ok: bool

		// Bootstrap workspace + human owner
		st, body, ok = test_http_call(
			p,
			"POST",
			"/v1/auth/bootstrap",
			"",
			`{"slug":"awen-pg","workspace_name":"Awen PG","handle":"ryan","display_name":"Ryan"}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

		// Spawn agent owned by Ryan
		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
			boot.token,
			`{"handle":"scout","display_name":"Scout Agent"}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

		// Create private channel and add agent
		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
			boot.token,
			`{"name":"secret-eng","kind":"private","topic":"Core engine work"}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &priv_ch, allocator = context.temp_allocator) == nil)

		Add_Member_Req :: struct {
			actor_id: string `json:"actor_id"`,
			role:     string `json:"role"`,
		}
		am_json, _ := json.marshal(Add_Member_Req{actor_id = agent.actor.id, role = "member"}, allocator = context.temp_allocator)
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", priv_ch.id),
			boot.token,
			string(am_json),
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)

		// Post root message with client_nonce + thread reply + reaction + read cursor
		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/messages", priv_ch.id),
			boot.token,
			`{"body":"Kickoff thread for Postgres hydration","client_nonce":"nonce-survives-restart"}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &root_msg, allocator = context.temp_allocator) == nil)

		Reply_Req :: struct {
			body:           string `json:"body"`,
			thread_root_id: string `json:"thread_root_id"`,
		}
		rep_json, _ := json.marshal(
			Reply_Req{body = "Hydration verified from agent", thread_root_id = root_msg.id},
			allocator = context.temp_allocator,
		)
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/messages", priv_ch.id),
			agent.token,
			string(rep_json),
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)

		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/messages/%s/reactions", root_msg.id),
			agent.token,
			`{"emoji":"rocket"}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)

		Read_Req :: struct {
			last_read_seq: i64  `json:"last_read_seq"`,
			manual_unread: bool `json:"manual_unread"`,
		}
		rd_json, _ := json.marshal(
			Read_Req{last_read_seq = root_msg.seq, manual_unread = false},
			allocator = context.temp_allocator,
		)
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/read", priv_ch.id),
			boot.token,
			string(rd_json),
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)

		// Start LiveKit Jam + ingest spoken transcript (for Postgres GIN FTS test!)
		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/jams", priv_ch.id),
			boot.token,
			`{"title":"Dagda Sync"}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		Jam_Resp :: struct {
			jam: protocol.Jam `json:"jam"`,
		}
		jr: Jam_Resp
		testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)
		jam_id = strings.clone(jr.jam.id, context.temp_allocator)

		Tr_Req :: struct {
			speaker_actor_id: string `json:"speaker_actor_id"`,
			speaker_label:    string `json:"speaker_label"`,
			text:             string `json:"text"`,
			start_ms:         i64    `json:"start_ms"`,
			end_ms:           i64    `json:"end_ms"`,
			is_final:         bool   `json:"is_final"`,
		}
		tr_json, _ := json.marshal(
			Tr_Req{
				speaker_actor_id = boot.actor.id,
				speaker_label    = "Ryan",
				text             = "We shipped the Dagda glyph atlas and color emoji renderer",
				start_ms         = 500,
				end_ms           = 3500,
				is_final         = true,
			},
			allocator = context.temp_allocator,
		)
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
			agent.token,
			string(tr_json),
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)

		last_seq_before_restart = store_latest_seq(&srv1.store)
		testing.expect(t, last_seq_before_restart >= 5)
	}

	// --- PHASE 2: Boot brand-new Server #2 from Postgres, verify full hydration, FTS & idempotency ---
	{
		srv2 := new(Server)
		defer free(srv2)
		err := server_init(srv2, Config{host = "127.0.0.1", port = 0, database_url = db_url})
		testing.expect_value(t, err, "")
		server_start_async(srv2)
		defer server_stop(srv2)

		p := srv2.bound_port
		st: int
		body: string
		ok: bool

		// Auth tokens survive restart
		st, body, ok = test_http_call(p, "GET", "/v1/me", agent.token, "")
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)
		testing.expect(t, strings.contains(body, `"handle":"scout"`))

		// Private channel + messages + reply_count survive restart
		st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/channels/%s/messages", priv_ch.id), agent.token, "")
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)
		testing.expect(t, strings.contains(body, "Kickoff thread for Postgres hydration"))
		testing.expect(t, strings.contains(body, `"reply_count":1`))

		// Idempotent client_nonce survives restart (returns 200 + same message id!)
		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/messages", priv_ch.id),
			boot.token,
			`{"body":"Kickoff thread for Postgres hydration","client_nonce":"nonce-survives-restart"}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)
		testing.expect(t, strings.contains(body, root_msg.id))

		// Monotonic seq continues cleanly above pre-restart seq
		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/messages", priv_ch.id),
			agent.token,
			`{"body":"Post-restart message verifying monotonic seq"}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		post_msg: protocol.Message
		testing.expect(t, json.unmarshal(transmute([]byte)body, &post_msg, allocator = context.temp_allocator) == nil)
		testing.expect(t, post_msg.seq > last_seq_before_restart, "new seq must exceed pre-restart seq")

		// Real Postgres GIN FTS with English stemming ("shipping" -> matches "shipped" in jam_transcript!)
		st, body, ok = test_http_call(
			p,
			"GET",
			fmt.tprintf("/v1/workspaces/%s/search?q=shipping+emoji", boot.workspace.id),
			agent.token,
			"",
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)
		testing.expect(t, strings.contains(body, `"source":"jam_transcript"`), "Postgres FTS should stem shipping -> shipped")
		testing.expect(t, strings.contains(body, "color emoji renderer"))

		// Transcripts endpoint also hydrated
		st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/jams/%s/transcripts", jam_id), agent.token, "")
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)
		testing.expect(t, strings.contains(body, "Dagda glyph atlas"))

		// Revoke human owner -> cascades to owned agent in Postgres
		st, _, ok = test_http_call(
			p,
			"DELETE",
			fmt.tprintf("/v1/workspaces/%s/actors/%s", boot.workspace.id, boot.actor.id),
			boot.token,
			"",
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)
	}

	// --- PHASE 3: Boot Server #3 and verify cascading revocation persisted across restart ---
	{
		srv3 := new(Server)
		defer free(srv3)
		err := server_init(srv3, Config{host = "127.0.0.1", port = 0, database_url = db_url})
		testing.expect_value(t, err, "")
		server_start_async(srv3)
		defer server_stop(srv3)

		p := srv3.bound_port
		st, _, ok := test_http_call(p, "GET", "/v1/me", agent.token, "")
		testing.expect(t, ok)
		testing.expect_value(t, st, 401)
	}
}
