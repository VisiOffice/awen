#+test
package protocol

import "core:crypto/rsa"
import "core:encoding/base64"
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
