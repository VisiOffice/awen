#+test
package protocol

import "core:crypto/rsa"
import "core:encoding/base64"
import "core:encoding/json"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
test_rfc6455_accept_vector :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Official RFC 6455 Section 4.2.2 test vector.
	got := compute_ws_accept("dGhlIHNhbXBsZSBub25jZQ==", context.temp_allocator)
	testing.expect_value(t, got, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
}

@(test)
test_ws_frame_roundtrip_masked_and_medium :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	msg := strings.repeat("awen-hello-", 25, context.temp_allocator) // 275 bytes (>125)
	mask := [4]byte{0x37, 0xFA, 0x21, 0x3D}

	wire := encode_ws_frame(.Text, transmute([]byte)msg, mask, context.temp_allocator)
	frame, consumed, ok := decode_ws_frame(wire, context.temp_allocator)

	testing.expect(t, ok, "frame decode should succeed")
	testing.expect_value(t, consumed, len(wire))
	testing.expect(t, frame.fin, "fin bit should be set")
	testing.expect_value(t, frame.opcode, Ws_Opcode.Text)
	testing.expect_value(t, string(frame.payload), msg)
}

@(test)
test_livekit_jwt_mint_and_verify :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	secret := "awen_dev_secret_change_in_production_32chars"
	tok, ok := mint_livekit_token("awen_dev_key", secret, "act_1", "Ryan", "jam_ch_general", 600, context.temp_allocator)
	testing.expect(t, ok, "mint_livekit_token should succeed")
	testing.expect(t, verify_hs256_jwt(tok, secret), "valid secret should verify")
	testing.expect(t, !verify_hs256_jwt(tok, "wrong_secret"), "wrong secret must fail")

	parts := strings.split(tok, ".", context.temp_allocator)
	testing.expect_value(t, len(parts), 3)
	payload, derr := base64.decode(parts[1], base64.DEC_URL_TABLE, context.temp_allocator)
	testing.expect(t, derr == nil, "payload should decode")
	testing.expect(t, strings.contains(string(payload), `"room":"jam_ch_general"`), "claims should include room")
	testing.expect(t, strings.contains(string(payload), `"roomJoin":true`), "claims should include roomJoin")
}

@(test)
test_hash_token_deterministic :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	h1 := hash_token("awen_secret_token", context.temp_allocator)
	h2 := hash_token("awen_secret_token", context.temp_allocator)
	testing.expect_value(t, len(h1), 64)
	testing.expect_value(t, h1, h2)
}

@(test)
test_s3_sigv4_presign_deterministic :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cfg := S3_Config{
		endpoint   = "http://127.0.0.1:9000",
		bucket     = "awen-media",
		region     = "us-east-1",
		access_key = "awen",
		secret_key = "awen_dev_password",
	}
	// Fixed UTC timestamp: 2026-12-14T12:00:00Z
	fixed, ok := time.components_to_time(2026, 12, 14, 12, 0, 0)
	testing.expect(t, ok)

	url := presign_s3_url(cfg, "PUT", "ws_1/ch_1/hello world.png", 900, fixed, context.temp_allocator)
	testing.expect(t, strings.has_prefix(url, "http://127.0.0.1:9000/awen-media/ws_1/ch_1/hello%20world.png?"))
	testing.expect(t, strings.contains(url, "X-Amz-Algorithm=AWS4-HMAC-SHA256"))
	testing.expect(t, strings.contains(url, "X-Amz-Credential=awen%2F20261214%2Fus-east-1%2Fs3%2Faws4_request"))
	testing.expect(t, strings.contains(url, "X-Amz-Date=20261214T120000Z"))
	testing.expect(t, strings.contains(url, "X-Amz-Expires=900"))
	testing.expect(t, strings.contains(url, "X-Amz-SignedHeaders=host"))
	testing.expect(t, strings.contains(url, "&X-Amz-Signature="))

	// Same inputs must produce identical signature.
	url2 := presign_s3_url(cfg, "PUT", "ws_1/ch_1/hello world.png", 900, fixed, context.temp_allocator)
	testing.expect_value(t, url, url2)
}

@(test)
test_pkce_s256_rfc7636_vector :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Official RFC 7636 Appendix B test vector.
	got := pkce_s256_challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", context.temp_allocator)
	testing.expect_value(t, got, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
}

@(test)
test_rs256_jwks_sign_and_verify :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	priv: rsa.Private_Key
	defer rsa.private_key_clear(&priv)
	testing.expect(t, rsa.private_key_generate(&priv, 2048), "RSA-2048 keygen should succeed")

	jwks_str, jok := export_jwks_json(&priv, "k1", context.temp_allocator)
	testing.expect(t, jok, "JWKS export should succeed")

	keys, pok := parse_jwks(transmute([]byte)jwks_str, context.temp_allocator)
	testing.expect(t, pok, "JWKS parse should succeed")

	tok, sok := sign_rs256_jwt(&priv, "k1", "JWT", `{"iss":"https://accounts.visioffice.app","sub":"u1"}`, context.temp_allocator)
	testing.expect(t, sok, "RS256 sign should succeed")

	hdr, payload, st := verify_rs256_jwt(tok, &keys, context.temp_allocator)
	testing.expect_value(t, st, RS256_Verify_Status.OK)
	testing.expect_value(t, hdr.kid, "k1")
	testing.expect(t, strings.contains(string(payload), `"sub":"u1"`))

	// Unknown kid must return Unknown_Kid (triggers JWKS refetch).
	tok2, _ := sign_rs256_jwt(&priv, "k2-rotated", "JWT", `{"sub":"u1"}`, context.temp_allocator)
	_, _, st2 := verify_rs256_jwt(tok2, &keys, context.temp_allocator)
	testing.expect_value(t, st2, RS256_Verify_Status.Unknown_Kid)

	// Tampered signature must fail.
	tampered := strings.concatenate({tok[:len(tok) - 2], "AA"}, context.temp_allocator)
	_, _, st3 := verify_rs256_jwt(tampered, &keys, context.temp_allocator)
	testing.expect_value(t, st3, RS256_Verify_Status.Invalid_Signature)
}

@(test)
test_message_approval_and_agent_draft_json :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	plain := Message{
		id           = "msg_1",
		seq          = 1,
		workspace_id = "ws_1",
		channel_id   = "ch_1",
		author_id    = "act_1",
		body         = "hello",
		created_at   = 100,
	}
	plain_bytes, perr := json.marshal(plain, allocator = context.temp_allocator)
	testing.expect(t, perr == nil)
	testing.expect(t, !strings.contains(string(plain_bytes), `"approval"`), "plain message must omit approval field")

	approved := plain
	approved.author_id = "agt_1"
	approved.approval = Message_Approval{
		approved_by = "act_1",
		edited      = true,
		draft_id    = "drf_1",
	}
	app_bytes, aerr := json.marshal(approved, allocator = context.temp_allocator)
	testing.expect(t, aerr == nil)
	testing.expect(t, strings.contains(string(app_bytes), `"approval":{`))
	testing.expect(t, strings.contains(string(app_bytes), `"approved_by":"act_1"`))
	testing.expect(t, strings.contains(string(app_bytes), `"edited":true`))

	decoded: Message
	testing.expect(t, json.unmarshal(app_bytes, &decoded, allocator = context.temp_allocator) == nil)
	app, has_app := decoded.approval.?
	testing.expect(t, has_app, "decoded message must retain approval metadata")
	testing.expect_value(t, app.approved_by, "act_1")
	testing.expect_value(t, app.edited, true)
	testing.expect_value(t, app.draft_id, "drf_1")

	draft := Agent_Draft{
		id             = "drf_1",
		workspace_id   = "ws_1",
		channel_id     = "ch_1",
		thread_root_id = "msg_root",
		agent_actor_id = "agt_1",
		body           = "proposed reply",
		state          = "pending",
		created_at     = 101,
	}
	dbytes, derr := json.marshal(draft, allocator = context.temp_allocator)
	testing.expect(t, derr == nil)
	testing.expect(t, !strings.contains(string(dbytes), `"resolved_by"`))
	decoded_draft: Agent_Draft
	testing.expect(t, json.unmarshal(dbytes, &decoded_draft, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, decoded_draft.id, "drf_1")
	testing.expect_value(t, decoded_draft.state, "pending")
	testing.expect_value(t, decoded_draft.thread_root_id, "msg_root")

	ext_draft := Agent_Draft{
		id                = "drf_ext_1",
		workspace_id      = "ws_1",
		channel_id        = "ch_1",
		thread_root_id    = "msg_root",
		agent_actor_id    = "agt_1",
		body              = "external email reply",
		state             = "failed",
		delivery_mode     = "external",
		external_ref      = "email:draft_42",
		edited            = true,
		delivery_error    = "SMTP 550 rejected",
		void_reason       = "",
		sending_timed_out = false,
		resolved_by       = "act_1",
		resolved_at       = 200,
		created_at        = 101,
	}
	ebytes, eerr := json.marshal(ext_draft, allocator = context.temp_allocator)
	testing.expect(t, eerr == nil)
	testing.expect(t, strings.contains(string(ebytes), `"delivery_mode":"external"`))
	testing.expect(t, strings.contains(string(ebytes), `"external_ref":"email:draft_42"`))
	testing.expect(t, strings.contains(string(ebytes), `"edited":true`))
	testing.expect(t, strings.contains(string(ebytes), `"delivery_error":"SMTP 550 rejected"`))
	decoded_ext: Agent_Draft
	testing.expect(t, json.unmarshal(ebytes, &decoded_ext, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, decoded_ext.delivery_mode, "external")
	testing.expect_value(t, decoded_ext.external_ref, "email:draft_42")
	testing.expect_value(t, decoded_ext.edited, true)
	testing.expect_value(t, decoded_ext.delivery_error, "SMTP 550 rejected")

	tr := Agent_Trigger{
		id                        = "trg_1",
		workspace_id              = "ws_1",
		agent_actor_id            = "agt_1",
		kind                      = "draft_resolved",
		channel_id                = "ch_1",
		thread_root_id            = "msg_root",
		source_seq                = 99,
		state                     = "pending",
		created_at                = 201,
		draft_id                  = "drf_ext_1",
		external_ref              = "email:draft_42",
		decision                  = "send",
		body                      = "external email reply",
		edited                    = false,
		resolver_actor_id         = "act_1",
		resolver_accounts_subject = "sub_ryan",
	}
	tbytes, terr := json.marshal(tr, allocator = context.temp_allocator)
	testing.expect(t, terr == nil)
	testing.expect(t, strings.contains(string(tbytes), `"kind":"draft_resolved"`))
	testing.expect(t, strings.contains(string(tbytes), `"edited":false`))
	testing.expect(t, strings.contains(string(tbytes), `"resolver_accounts_subject":"sub_ryan"`))
	decoded_tr: Agent_Trigger
	testing.expect(t, json.unmarshal(tbytes, &decoded_tr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, decoded_tr.draft_id, "drf_ext_1")
	testing.expect_value(t, decoded_tr.decision, "send")
	testing.expect_value(t, decoded_tr.resolver_accounts_subject, "sub_ryan")
	ed_val, has_ed := decoded_tr.edited.?
	testing.expect(t, has_ed && !ed_val)
}

@(test)
test_livekit_subscriber_token_and_jam_transcribing_json :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	secret := "awen_dev_secret_change_in_production_32chars"
	tok, ok := mint_livekit_subscriber_token("awen_dev_key", secret, "awen_stt_jam_1", "Awen Transcription", "awen_ch_1_jam_1", 600, context.temp_allocator)
	testing.expect(t, ok, "mint_livekit_subscriber_token should succeed")
	testing.expect(t, verify_hs256_jwt(tok, secret), "valid secret should verify")
	testing.expect(t, !verify_hs256_jwt(tok, "wrong_secret"), "wrong secret must fail")

	parts := strings.split(tok, ".", context.temp_allocator)
	testing.expect_value(t, len(parts), 3)
	payload, derr := base64.decode(parts[1], base64.DEC_URL_TABLE, context.temp_allocator)
	testing.expect(t, derr == nil, "payload should decode")
	s := string(payload)
	testing.expect(t, strings.contains(s, `"room":"awen_ch_1_jam_1"`), "claims should include room")
	testing.expect(t, strings.contains(s, `"roomJoin":true`), "claims should include roomJoin:true")
	testing.expect(t, strings.contains(s, `"canPublish":false`), "claims should include canPublish:false")
	testing.expect(t, strings.contains(s, `"canSubscribe":true`), "claims should include canSubscribe:true")
	testing.expect(t, strings.contains(s, `"canPublishData":false`), "claims should include canPublishData:false")
	testing.expect(t, strings.contains(s, `"hidden":true`), "claims should include hidden:true")

	// Regular token omits hidden.
	reg_tok, rok := mint_livekit_token("awen_dev_key", secret, "act_1", "Alice", "awen_ch_1_jam_1", 600, context.temp_allocator)
	testing.expect(t, rok)
	reg_parts := strings.split(reg_tok, ".", context.temp_allocator)
	reg_payload, _ := base64.decode(reg_parts[1], base64.DEC_URL_TABLE, context.temp_allocator)
	testing.expect(t, !strings.contains(string(reg_payload), `"hidden"`), "regular participant token must omit hidden")

	// Jam JSON includes transcribing boolean.
	jam := Jam{
		id           = "jam_1",
		workspace_id = "ws_1",
		channel_id   = "ch_1",
		livekit_room = "awen_ch_1_jam_1",
		title        = "Standup",
		status       = "active",
		started_by   = "act_1",
		started_at   = 1000,
		transcribing = true,
	}
	jbytes, jerr := json.marshal(jam, allocator = context.temp_allocator)
	testing.expect(t, jerr == nil)
	testing.expect(t, strings.contains(string(jbytes), `"transcribing":true`))
	decoded: Jam
	testing.expect(t, json.unmarshal(jbytes, &decoded, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, decoded.transcribing, true)
}

@(test)
test_agent_suggestion_and_channel_autonomy_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	sug := Agent_Suggestion{
		id              = "sug_1",
		workspace_id    = "ws_1",
		channel_id      = "ch_1",
		thread_root_id  = "msg_1",
		agent_actor_id  = "agt_1",
		summary         = "Draft release notes from this thread",
		proposed_action = "Summarize commits and post release notes draft in thread msg_1",
		state           = "pending",
		created_at      = 1765897200,
		expires_at      = 1765983600,
	}
	sbytes, serr := json.marshal(sug, allocator = context.temp_allocator)
	testing.expect(t, serr == nil)

	decoded_sug: Agent_Suggestion
	testing.expect(t, json.unmarshal(sbytes, &decoded_sug, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, decoded_sug.id, "sug_1")
	testing.expect_value(t, decoded_sug.summary, sug.summary)
	testing.expect_value(t, decoded_sug.proposed_action, sug.proposed_action)
	testing.expect_value(t, decoded_sug.state, "pending")
	testing.expect_value(t, decoded_sug.expires_at, i64(1765983600))

	ov := Agent_Channel_Autonomy{
		workspace_id   = "ws_1",
		agent_actor_id = "agt_1",
		channel_id     = "ch_1",
		autonomy       = "suggest",
		updated_by     = "act_1",
		updated_at     = 1765897200,
	}
	obytes, oerr := json.marshal(ov, allocator = context.temp_allocator)
	testing.expect(t, oerr == nil)

	decoded_ov: Agent_Channel_Autonomy
	testing.expect(t, json.unmarshal(obytes, &decoded_ov, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, decoded_ov.autonomy, "suggest")
	testing.expect_value(t, decoded_ov.channel_id, "ch_1")

	tr := Agent_Trigger{
		id             = "trg_1",
		workspace_id   = "ws_1",
		agent_actor_id = "agt_1",
		kind           = "channel_activity",
		channel_id     = "ch_1",
		message_ids    = []string{"msg_1", "msg_2"},
		source_seq     = 42,
		state          = "pending",
		created_at     = 1765897200,
	}
	tbytes, terr := json.marshal(tr, allocator = context.temp_allocator)
	testing.expect(t, terr == nil)

	decoded_tr: Agent_Trigger
	testing.expect(t, json.unmarshal(tbytes, &decoded_tr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, decoded_tr.kind, "channel_activity")
	testing.expect_value(t, len(decoded_tr.message_ids), 2)
	testing.expect_value(t, decoded_tr.message_ids[0], "msg_1")
	testing.expect_value(t, decoded_tr.message_ids[1], "msg_2")

	// Actor.accounts_subject is serialized when set and omitted when empty.
	oidc_actor := Actor{
		id               = "act_1",
		workspace_id     = "ws_1",
		user_id          = "usr_1",
		accounts_subject = "sub-alice-123",
		kind             = "human",
		handle           = "alice",
		display_name     = "Alice",
		status           = "active",
		created_at       = 1765897200,
	}
	ab, aerr := json.marshal(oidc_actor, allocator = context.temp_allocator)
	testing.expect(t, aerr == nil)
	testing.expect(t, strings.contains(string(ab), `"accounts_subject":"sub-alice-123"`))
	decoded_actor: Actor
	testing.expect(t, json.unmarshal(ab, &decoded_actor, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, decoded_actor.accounts_subject, "sub-alice-123")

	agent_actor := Actor{
		id           = "agt_1",
		workspace_id = "ws_1",
		kind         = "agent",
		handle       = "bridge",
		display_name = "Bridge",
		status       = "active",
		created_at   = 1765897200,
	}
	agb, agerr := json.marshal(agent_actor, allocator = context.temp_allocator)
	testing.expect(t, agerr == nil)
	testing.expect(t, !strings.contains(string(agb), "accounts_subject"))

	// thread_reaction trigger + context fields round-trip cleanly.
	rx_tr := Agent_Trigger{
		id                = "trg_rx_1",
		workspace_id      = "ws_1",
		agent_actor_id    = "agt_1",
		kind              = "thread_reaction",
		channel_id        = "ch_1",
		thread_root_id    = "msg_root",
		message_id        = "msg_root",
		source_seq        = 77,
		state             = "pending",
		created_at        = 1765897200,
		reaction_actor_id = "act_1",
		emoji             = "✅",
		action            = "added",
	}
	rx_ctx := Agent_Trigger_Context{
		channel_id     = "ch_1",
		channel_name   = "support",
		channel_kind   = "public",
		thread_root_id = "msg_root",
		message_id     = "msg_root",
		emoji          = "✅",
		action         = "added",
		author         = oidc_actor,
	}
	del := Agent_Trigger_Delivery{trigger = rx_tr, ctx = rx_ctx}
	db, derr := json.marshal(del, allocator = context.temp_allocator)
	testing.expect(t, derr == nil)
	decoded_del: Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(db, &decoded_del, allocator = context.temp_allocator) == nil)
	dtr, has_dtr := decoded_del.trigger.?
	testing.expect(t, has_dtr)
	testing.expect_value(t, dtr.kind, "thread_reaction")
	testing.expect_value(t, dtr.emoji, "✅")
	testing.expect_value(t, dtr.action, "added")
	testing.expect_value(t, dtr.reaction_actor_id, "act_1")
	dctx, has_dctx := decoded_del.ctx.?
	testing.expect(t, has_dctx)
	testing.expect_value(t, dctx.message_id, "msg_root")
	testing.expect_value(t, dctx.emoji, "✅")
	testing.expect_value(t, dctx.action, "added")
	dauth, has_dauth := dctx.author.?
	testing.expect(t, has_dauth)
	testing.expect_value(t, dauth.accounts_subject, "sub-alice-123")
}

@(test)
test_typing_ephemeral_json_roundtrip_and_omitempty :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Channel-level typing omits thread_root_id and label.
	ch_frame := Typing_Ephemeral{
		op         = "ephemeral",
		type       = "typing",
		channel_id = "ch_1",
		actor_id   = "act_1",
		ts         = 1734180002,
	}
	ch_bytes, ch_err := json.marshal(ch_frame, allocator = context.temp_allocator)
	testing.expect(t, ch_err == nil)
	ch_str := string(ch_bytes)
	testing.expect(t, !strings.contains(ch_str, "thread_root_id"), "channel typing should omit empty thread_root_id")
	testing.expect(t, !strings.contains(ch_str, "label"), "channel typing should omit empty label")

	// Thread-scoped typing with agent label includes both fields.
	th_frame := Typing_Ephemeral{
		op             = "ephemeral",
		type           = "typing",
		channel_id     = "ch_1",
		thread_root_id = "msg_1",
		actor_id       = "act_2",
		label          = "Visitor",
		ts             = 1734180002,
	}
	th_bytes, th_err := json.marshal(th_frame, allocator = context.temp_allocator)
	testing.expect(t, th_err == nil)
	th_str := string(th_bytes)
	testing.expect(t, strings.contains(th_str, `"thread_root_id":"msg_1"`))
	testing.expect(t, strings.contains(th_str, `"label":"Visitor"`))

	decoded: Typing_Ephemeral
	testing.expect(t, json.unmarshal(th_bytes, &decoded, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, decoded.channel_id, "ch_1")
	testing.expect_value(t, decoded.thread_root_id, "msg_1")
	testing.expect_value(t, decoded.actor_id, "act_2")
	testing.expect_value(t, decoded.label, "Visitor")
	testing.expect_value(t, decoded.ts, i64(1734180002))
}

@(test)
test_external_thread_and_internal_note_json :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	plain := Message{
		id           = "msg_1",
		seq          = 1,
		workspace_id = "ws_1",
		channel_id   = "ch_1",
		author_id    = "act_1",
		body         = "hello",
		created_at   = 100,
	}
	plain_bytes, perr := json.marshal(plain, allocator = context.temp_allocator)
	testing.expect(t, perr == nil)
	testing.expect(t, !strings.contains(string(plain_bytes), `"external_thread"`), "plain message must omit external_thread")
	testing.expect(t, !strings.contains(string(plain_bytes), `"internal":true`), "plain message must not have internal:true")

	ext_root := plain
	ext_root.author_id = "agt_1"
	ext_root.external_thread = External_Thread{
		app     = "chat",
		channel = "web-widget",
		label   = "Chat visitor",
		state   = "waiting",
		url     = "https://chat.visioffice.app/conversations/conv_1",
	}
	ext_bytes, eerr := json.marshal(ext_root, allocator = context.temp_allocator)
	testing.expect(t, eerr == nil)
	testing.expect(t, strings.contains(string(ext_bytes), `"external_thread":{`))
	testing.expect(t, strings.contains(string(ext_bytes), `"state":"waiting"`))
	testing.expect(t, strings.contains(string(ext_bytes), `"url":"https://chat.visioffice.app/conversations/conv_1"`))

	decoded_root: Message
	testing.expect(t, json.unmarshal(ext_bytes, &decoded_root, allocator = context.temp_allocator) == nil)
	ext, has_ext := decoded_root.external_thread.?
	testing.expect(t, has_ext, "decoded message must retain external_thread")
	testing.expect_value(t, ext.app, "chat")
	testing.expect_value(t, ext.channel, "web-widget")
	testing.expect_value(t, ext.label, "Chat visitor")
	testing.expect_value(t, ext.state, "waiting")
	testing.expect_value(t, ext.url, "https://chat.visioffice.app/conversations/conv_1")

	note := plain
	note.id = "msg_2"
	note.thread_root_id = "msg_1"
	note.internal = true
	note_bytes, nerr := json.marshal(note, allocator = context.temp_allocator)
	testing.expect(t, nerr == nil)
	testing.expect(t, strings.contains(string(note_bytes), `"internal":true`))

	decoded_note: Message
	testing.expect(t, json.unmarshal(note_bytes, &decoded_note, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, decoded_note.internal, true)
	testing.expect_value(t, decoded_note.thread_root_id, "msg_1")
}

@(test)
test_trigger_context_thread_recent_and_authors_json :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Empty thread_messages, recent_messages, and authors are omitted cleanly.
	minimal_ctx := Agent_Trigger_Context{
		channel_id   = "ch_1",
		channel_name = "general",
		channel_kind = "public",
	}
	min_bytes, merr := json.marshal(minimal_ctx, allocator = context.temp_allocator)
	testing.expect(t, merr == nil)
	min_str := string(min_bytes)
	testing.expect(t, !strings.contains(min_str, `"thread_messages"`), "empty thread_messages should be omitted")
	testing.expect(t, !strings.contains(min_str, `"recent_messages"`), "empty recent_messages should be omitted")
	testing.expect(t, !strings.contains(min_str, `"authors"`), "empty authors should be omitted")

	// Populated thread_messages, recent_messages, and authors round-trip cleanly.
	alice := Actor{
		id           = "act_alice",
		workspace_id = "ws_1",
		kind         = "human",
		handle       = "alice",
		display_name = "Alice",
		status       = "active",
		created_at   = 100,
	}
	bob := Actor{
		id           = "act_bob",
		workspace_id = "ws_1",
		kind         = "human",
		handle       = "bob",
		display_name = "Bob",
		status       = "active",
		created_at   = 101,
	}
	authors := make(map[string]Actor, 2, context.temp_allocator)
	authors["act_alice"] = alice
	authors["act_bob"] = bob

	full_ctx := Agent_Trigger_Context{
		channel_id     = "ch_1",
		channel_name   = "eng",
		channel_kind   = "public",
		thread_root_id = "msg_root",
		thread_messages = {
			Message{id = "msg_root", seq = 1, workspace_id = "ws_1", channel_id = "ch_1", author_id = "act_alice", body = "Root", created_at = 100},
			Message{id = "msg_rep1", seq = 2, workspace_id = "ws_1", channel_id = "ch_1", thread_root_id = "msg_root", author_id = "act_bob", body = "Reply", created_at = 101},
		},
		recent_messages = {
			Message{id = "msg_prev", seq = 1, workspace_id = "ws_1", channel_id = "ch_1", author_id = "act_alice", body = "Earlier", created_at = 99},
		},
		authors = authors,
	}
	full_bytes, ferr := json.marshal(full_ctx, allocator = context.temp_allocator)
	testing.expect(t, ferr == nil)
	decoded: Agent_Trigger_Context
	testing.expect(t, json.unmarshal(full_bytes, &decoded, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(decoded.thread_messages), 2)
	testing.expect_value(t, decoded.thread_messages[0].id, "msg_root")
	testing.expect_value(t, decoded.thread_messages[1].id, "msg_rep1")
	testing.expect_value(t, len(decoded.recent_messages), 1)
	testing.expect_value(t, decoded.recent_messages[0].id, "msg_prev")
	testing.expect_value(t, len(decoded.authors), 2)
	testing.expect_value(t, decoded.authors["act_alice"].handle, "alice")
	testing.expect_value(t, decoded.authors["act_bob"].display_name, "Bob")
}
