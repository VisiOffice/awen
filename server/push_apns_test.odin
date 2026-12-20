package server

import "core:crypto/ecdsa"
import "core:crypto/x509"
import "core:encoding/base64"
import "core:encoding/json"
import "core:encoding/pem"
import "core:os"
import "core:strings"
import "core:testing"

import "awen:protocol"

@(private = "file")
generate_test_p8_pem :: proc(
	t: ^testing.T,
	allocator := context.temp_allocator,
) -> (
	pem_str: string,
	pub_key: ecdsa.Public_Key,
) {
	priv: ecdsa.Private_Key
	ok := ecdsa.private_key_generate(&priv, .SECP256R1)
	testing.expect(t, ok, "expected ECDSA P-256 key generation to succeed")
	defer ecdsa.private_key_clear(&priv)

	ecdsa.public_key_set_priv(&pub_key, &priv)

	priv_bytes: [32]byte
	pub_bytes: [65]byte
	ecdsa.private_key_bytes(&priv, priv_bytes[:])
	ecdsa.public_key_bytes(&pub_key, pub_bytes[:])

	der, xerr := x509.marshal_pkcs8(
		x509.Private_Key{
			algorithm = .ECDSA_P256,
			private   = priv_bytes[:],
			public    = pub_bytes[:],
		},
		context.temp_allocator,
	)
	testing.expect_value(t, xerr, x509.Error.None)

	pem_bytes, perr := pem.encode(pem.LABEL_PRIVATE_KEY, der, true, allocator)
	testing.expect(t, perr == nil, "expected PEM encoding to succeed")
	return string(pem_bytes), pub_key
}

@(private = "file")
verify_apns_jwt_structure_and_sig :: proc(
	t: ^testing.T,
	jwt: string,
	pub_key: ^ecdsa.Public_Key,
	expected_kid: string,
	expected_team_id: string,
	expected_iat: i64,
) {
	parts := strings.split(jwt, ".", context.temp_allocator)
	testing.expect_value(t, len(parts), 3)
	if len(parts) != 3 {
		return
	}

	// Ensure unpadded base64url (RFC 7515: no '=', '+', or '/').
	for p in parts {
		testing.expect(t, len(p) > 0, "JWT segment must not be empty")
		testing.expect(t, !strings.contains(p, "="), "JWT segment must not have '=' padding")
		testing.expect(t, !strings.contains(p, "+"), "JWT segment must use base64url (no '+')")
		testing.expect(t, !strings.contains(p, "/"), "JWT segment must use base64url (no '/')")
	}

	// Decode and validate header.
	hdr_bytes, herr := base64.decode(parts[0], base64.DEC_URL_TABLE, context.temp_allocator)
	testing.expect(t, herr == nil, "header base64url decode must succeed")
	hdr: APNs_JWT_Header
	testing.expect(t, json.unmarshal(hdr_bytes, &hdr, allocator = context.temp_allocator) == nil, "header JSON must parse")
	testing.expect_value(t, hdr.alg, "ES256")
	testing.expect_value(t, hdr.kid, expected_kid)

	// Decode and validate claims.
	claims_bytes, cerr := base64.decode(parts[1], base64.DEC_URL_TABLE, context.temp_allocator)
	testing.expect(t, cerr == nil, "claims base64url decode must succeed")
	claims: APNs_JWT_Claims
	testing.expect(t, json.unmarshal(claims_bytes, &claims, allocator = context.temp_allocator) == nil, "claims JSON must parse")
	testing.expect_value(t, claims.iss, expected_team_id)
	testing.expect_value(t, claims.iat, expected_iat)

	// Decode signature: ES256 requires raw 64-byte (r || s), NOT ASN.1 DER.
	sig_bytes, serr := base64.decode(parts[2], base64.DEC_URL_TABLE, context.temp_allocator)
	testing.expect(t, serr == nil, "signature base64url decode must succeed")
	testing.expect_value(t, len(sig_bytes), 64)

	// Cryptographically verify raw ES256 signature against the P-256 public key.
	signing_input := strings.concatenate({parts[0], ".", parts[1]}, context.temp_allocator)
	testing.expect(
		t,
		ecdsa.verify_raw(pub_key, .SHA256, transmute([]byte)signing_input, sig_bytes),
		"ES256 raw signature must verify against public key",
	)

	// Negative test: tampered signing input must fail verification.
	tampered := strings.concatenate({signing_input, "x"}, context.temp_allocator)
	testing.expect(
		t,
		!ecdsa.verify_raw(pub_key, .SHA256, transmute([]byte)tampered, sig_bytes),
		"tampered JWT must fail signature verification",
	)
}

@(test)
test_apns_es256_jwt_mint_and_verify :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	pem_str, pub_key := generate_test_p8_pem(t)
	defer ecdsa.public_key_clear(&pub_key)

	signer: APNs_Token_Signer
	err := apns_signer_init(&signer, "ABC123DEFG", "TEAM987654", pem_str)
	testing.expect_value(t, err, "")
	defer apns_signer_destroy(&signer)

	t0: i64 = 1750000000
	tok, ok := apns_signer_get_token(&signer, t0, context.temp_allocator)
	testing.expect(t, ok, "expected APNs JWT minting to succeed")
	verify_apns_jwt_structure_and_sig(t, tok, &pub_key, "ABC123DEFG", "TEAM987654", t0)
}

@(test)
test_apns_token_caching_and_50min_refresh :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	pem_str, pub_key := generate_test_p8_pem(t)
	defer ecdsa.public_key_clear(&pub_key)

	signer: APNs_Token_Signer
	err := apns_signer_init(&signer, "KEY0123456", "TEAM012345", pem_str)
	testing.expect_value(t, err, "")
	defer apns_signer_destroy(&signer)

	t0: i64 = 1750001000
	tok1, ok1 := apns_signer_get_token(&signer, t0, context.temp_allocator)
	testing.expect(t, ok1)

	// 30 minutes later: must return the exact same cached JWT.
	tok_mid, ok_mid := apns_signer_get_token(&signer, t0 + 30 * 60, context.temp_allocator)
	testing.expect(t, ok_mid)
	testing.expect_value(t, tok_mid, tok1)

	// 49m59s later: still inside the 50-minute cache window.
	tok_edge, ok_edge := apns_signer_get_token(&signer, t0 + APNS_TOKEN_REFRESH_SECS - 1, context.temp_allocator)
	testing.expect(t, ok_edge)
	testing.expect_value(t, tok_edge, tok1)

	// Exactly 50 minutes later: must mint a fresh JWT with the new iat.
	t_refresh := t0 + APNS_TOKEN_REFRESH_SECS
	tok2, ok2 := apns_signer_get_token(&signer, t_refresh, context.temp_allocator)
	testing.expect(t, ok2)
	testing.expect(t, tok2 != tok1, "expected fresh token after 50-minute refresh interval")
	verify_apns_jwt_structure_and_sig(t, tok2, &pub_key, "KEY0123456", "TEAM012345", t_refresh)
}

@(test)
test_apns_escaped_newlines_file_path_and_override :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	pem_str, pub_key := generate_test_p8_pem(t)
	defer ecdsa.public_key_clear(&pub_key)

	// 1. Literal "\n" escaped PEM (common in single-line env vars / Docker secrets).
	escaped_pem, _ := strings.replace_all(pem_str, "\n", "\\n", context.temp_allocator)
	signer_env: APNs_Token_Signer
	err_env := apns_signer_init_from_config(
		&signer_env,
		Push_Config{
			apns_key_id      = "ENVKEY1234",
			apns_team_id     = "ENVTEAM123",
			apns_private_key = escaped_pem,
		},
	)
	testing.expect_value(t, err_env, "")
	defer apns_signer_destroy(&signer_env)

	t0: i64 = 1750005000
	tok_env, ok_env := apns_signer_get_token(&signer_env, t0, context.temp_allocator)
	testing.expect(t, ok_env)
	verify_apns_jwt_structure_and_sig(t, tok_env, &pub_key, "ENVKEY1234", "ENVTEAM123", t0)

	// 2. AWEN_APNS_PRIVATE_KEY_PATH file loading.
	tmp_path := "/tmp/awen_test_apns_authkey.p8"
	werr := os.write_entire_file(tmp_path, transmute([]byte)pem_str)
	testing.expect(t, werr == nil, "writing temp .p8 file should succeed")
	defer os.remove(tmp_path)

	cfg_file := Push_Config{
		apns_key_id           = "FILEKEY123",
		apns_team_id          = "FILETEAM12",
		apns_private_key_path = tmp_path,
	}
	testing.expect(t, push_config_enabled(cfg_file), "push_config_enabled must be true for .p8 auto-signing")

	signer_file: APNs_Token_Signer
	err_file := apns_signer_init_from_config(&signer_file, cfg_file)
	testing.expect_value(t, err_file, "")
	defer apns_signer_destroy(&signer_file)

	tok_file, ok_file := push_resolve_apns_bearer(cfg_file, &signer_file, t0, context.temp_allocator)
	testing.expect(t, ok_file)
	verify_apns_jwt_structure_and_sig(t, tok_file, &pub_key, "FILEKEY123", "FILETEAM12", t0)

	// 3. Direct AWEN_APNS_BEARER_TOKEN override must take precedence over auto-signer.
	cfg_override := cfg_file
	cfg_override.apns_bearer_token = "direct-override-token-xyz"
	tok_ovr, ok_ovr := push_resolve_apns_bearer(cfg_override, &signer_file, t0, context.temp_allocator)
	testing.expect(t, ok_ovr)
	testing.expect_value(t, tok_ovr, "direct-override-token-xyz")

	// 4. Invalid PEM must return a descriptive error.
	bad_signer: APNs_Token_Signer
	bad_err := apns_signer_init(&bad_signer, "KEY1234567", "TEAM123456", "not-a-valid-pem")
	testing.expect(t, bad_err != "", "invalid PEM must return an error")
}

@(test)
test_apns_payload_blind_wake_and_rich_alerts :: proc(t: ^testing.T) {
	// 1. blind_wake == true must NEVER leak message text, sender, or channel name.
	blind_dev := protocol.Push_Device{
		platform     = "apns",
		device_token = "deadbeef",
		blind_wake   = true,
	}
	blind_body, blind_type, blind_prio, blind_ok := build_apns_payload(
		blind_dev,
		"ws_1",
		"ch_secret",
		42,
		"Alice",
		"board-confidential",
		"private",
		"Top secret numbers",
		context.temp_allocator,
	)
	testing.expect(t, blind_ok)
	testing.expect_value(t, blind_type, "alert")
	testing.expect_value(t, blind_prio, "10")
	testing.expect(t, strings.contains(blind_body, `"title":"Awen"`))
	testing.expect(t, strings.contains(blind_body, `"body":"New message"`))
	testing.expect(t, strings.contains(blind_body, `"channel_id":"ch_secret"`))
	testing.expect(t, !strings.contains(blind_body, "Top secret"))
	testing.expect(t, !strings.contains(blind_body, "Alice"))
	testing.expect(t, !strings.contains(blind_body, "board-confidential"))

	// 2. blind_wake == false in a channel includes #channel title, sender subtitle, and preview.
	rich_dev := protocol.Push_Device{
		platform     = "apns",
		device_token = "deadbeef",
		blind_wake   = false,
	}
	ch_body, ch_type, ch_prio, ch_ok := build_apns_payload(
		rich_dev,
		"ws_1",
		"ch_gen",
		43,
		"Robert O'Neill",
		"general",
		"public",
		"Ship it!",
		context.temp_allocator,
	)
	testing.expect(t, ch_ok)
	testing.expect_value(t, ch_type, "alert")
	testing.expect_value(t, ch_prio, "10")
	testing.expect(t, strings.contains(ch_body, `"title":"#general"`))
	testing.expect(t, strings.contains(ch_body, `"subtitle":"Robert O'Neill"`))
	testing.expect(t, strings.contains(ch_body, `"body":"Ship it!"`))
	testing.expect(t, strings.contains(ch_body, `"thread-id":"ch_gen"`))

	// 3. blind_wake == false in a DM uses sender as title without redundant subtitle.
	dm_body, _, _, dm_ok := build_apns_payload(
		rich_dev,
		"ws_1",
		"ch_dm",
		44,
		"Robert O'Neill",
		"Robert O'Neill",
		"dm",
		"Hey there",
		context.temp_allocator,
	)
	testing.expect(t, dm_ok)
	testing.expect(t, strings.contains(dm_body, `"title":"Robert O'Neill"`))
	testing.expect(t, !strings.contains(dm_body, `"subtitle"`))
	testing.expect(t, strings.contains(dm_body, `"body":"Hey there"`))

	// 4. Preview normalization collapses whitespace and handles attachment-only messages.
	testing.expect_value(t, push_preview_text("  hello\n\tworld  ", false), "hello world")
	testing.expect_value(t, push_preview_text("", true), "Sent an attachment")
	testing.expect_value(t, push_preview_text("", false), "New message")
}
