package server

import "core:bytes"
import "core:crypto"
import "core:crypto/ecdsa"
import "core:encoding/asn1"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"

import "awen:protocol"

// Apple APNs provider tokens expire after 60 minutes and Apple recommends refreshing
// no more frequently than once every 20 minutes; 50 minutes sits safely inside that window.
APNS_TOKEN_REFRESH_SECS :: 50 * 60

@(rodata, private = "file")
APNS_OID_EC_PUBLIC_KEY := []byte{0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01} // 1.2.840.10045.2.1

@(rodata, private = "file")
APNS_OID_CURVE_P256 := []byte{0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07} // 1.2.840.10045.3.1.7 (prime256v1)

APNs_JWT_Header :: struct {
	alg: string `json:"alg"`,
	kid: string `json:"kid"`,
}

APNs_JWT_Claims :: struct {
	iss: string `json:"iss"`,
	iat: i64    `json:"iat"`,
}

APNs_Token_Signer :: struct {
	mu:           sync.Mutex,
	configured:   bool,
	key_id:       string,
	team_id:      string,
	priv_key:     ecdsa.Private_Key,
	cached_token: string,
	cached_at:    i64,
}

apns_config_auto_enabled :: proc(cfg: Push_Config) -> bool {
	return cfg.apns_key_id != "" &&
		cfg.apns_team_id != "" &&
		(cfg.apns_private_key != "" || cfg.apns_private_key_path != "")
}

apns_signer_init :: proc(s: ^APNs_Token_Signer, key_id, team_id, private_key_pem: string) -> string {
	kid := strings.trim_space(key_id)
	tid := strings.trim_space(team_id)
	if kid == "" {
		return "APNs key_id (AWEN_APNS_KEY_ID) is required"
	}
	if tid == "" {
		return "APNs team_id (AWEN_APNS_TEAM_ID) is required"
	}
	if strings.trim_space(private_key_pem) == "" {
		return "APNs private key PEM is required"
	}

	priv, err := apns_parse_p8_private_key(private_key_pem)
	if err != "" {
		return err
	}

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	apns_signer_clear_locked(s)
	s.key_id = strings.clone(kid)
	s.team_id = strings.clone(tid)
	ecdsa.private_key_set(&s.priv_key, &priv)
	ecdsa.private_key_clear(&priv)
	s.configured = true
	return ""
}

apns_signer_init_from_config :: proc(s: ^APNs_Token_Signer, cfg: Push_Config) -> string {
	// If no auto-signing env vars are set at all, leave signer disabled.
	any_auto := cfg.apns_key_id != "" ||
		cfg.apns_team_id != "" ||
		cfg.apns_private_key != "" ||
		cfg.apns_private_key_path != ""
	if !any_auto {
		return ""
	}
	// If a direct bearer token override is set and auto-signing isn't fully configured,
	// allow the override without failing startup.
	if cfg.apns_bearer_token != "" && !apns_config_auto_enabled(cfg) {
		return ""
	}

	pem_data := cfg.apns_private_key
	loaded_file: []byte
	defer if len(loaded_file) > 0 {
		crypto.zero_explicit(raw_data(loaded_file), len(loaded_file))
		delete(loaded_file)
	}
	if strings.trim_space(pem_data) == "" && cfg.apns_private_key_path != "" {
		data, rerr := os.read_entire_file(cfg.apns_private_key_path, context.allocator)
		if rerr != nil {
			return fmt.aprintf("failed to read AWEN_APNS_PRIVATE_KEY_PATH %q: %v", cfg.apns_private_key_path, rerr)
		}
		loaded_file = data
		pem_data = string(loaded_file)
	}

	return apns_signer_init(s, cfg.apns_key_id, cfg.apns_team_id, pem_data)
}

apns_signer_destroy :: proc(s: ^APNs_Token_Signer) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	apns_signer_clear_locked(s)
}

@(private = "file")
apns_signer_clear_locked :: proc(s: ^APNs_Token_Signer) {
	ecdsa.private_key_clear(&s.priv_key)
	if s.key_id != "" {
		delete(s.key_id)
		s.key_id = ""
	}
	if s.team_id != "" {
		delete(s.team_id)
		s.team_id = ""
	}
	if s.cached_token != "" {
		delete(s.cached_token)
		s.cached_token = ""
	}
	s.cached_at = 0
	s.configured = false
}

// Returns a valid ES256 APNs provider JWT, reusing the cached token for up to
// APNS_TOKEN_REFRESH_SECS (50 minutes). Pass now_unix == 0 to use wall-clock time.
apns_signer_get_token :: proc(
	s: ^APNs_Token_Signer,
	now_unix: i64 = 0,
	allocator := context.temp_allocator,
) -> (
	token: string,
	ok: bool,
) {
	now := now_unix if now_unix > 0 else protocol.now_unix()

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if !s.configured {
		return "", false
	}

	if s.cached_token != "" && now >= s.cached_at && (now - s.cached_at) < APNS_TOKEN_REFRESH_SECS {
		return strings.clone(s.cached_token, allocator), true
	}

	fresh, err := apns_mint_jwt(&s.priv_key, s.key_id, s.team_id, now, context.allocator)
	if err != "" {
		return "", false
	}
	if s.cached_token != "" {
		delete(s.cached_token)
	}
	s.cached_token = fresh
	s.cached_at = now
	return strings.clone(s.cached_token, allocator), true
}

// Resolves the APNs bearer token for an outgoing push request.
// Explicit AWEN_APNS_BEARER_TOKEN always takes precedence as a direct override;
// otherwise falls back to the auto-signed ES256 provider JWT from the .p8 key.
push_resolve_apns_bearer :: proc(
	cfg: Push_Config,
	signer: ^APNs_Token_Signer,
	now_unix: i64 = 0,
	allocator := context.temp_allocator,
) -> (
	token: string,
	ok: bool,
) {
	if cfg.apns_bearer_token != "" {
		return strings.clone(cfg.apns_bearer_token, allocator), true
	}
	if signer == nil {
		return "", false
	}
	return apns_signer_get_token(signer, now_unix, allocator)
}

// Mints an ES256 (ECDSA P-256 + SHA-256) JWT for Apple APNs provider authentication.
// Produces a 3-part base64url (unpadded) JWT whose signature is the raw 64-byte (r || s)
// concatenation per RFC 7515 / RFC 7518 (NOT ASN.1 DER).
apns_mint_jwt :: proc(
	priv_key: ^ecdsa.Private_Key,
	key_id: string,
	team_id: string,
	issued_at: i64,
	allocator := context.temp_allocator,
) -> (
	token: string,
	err: string,
) {
	if priv_key == nil || ecdsa.curve(priv_key) != .SECP256R1 {
		return "", "APNs JWT signing requires an ECDSA P-256 private key"
	}

	hdr_bytes, herr := json.marshal(
		APNs_JWT_Header{alg = "ES256", kid = key_id},
		allocator = context.temp_allocator,
	)
	if herr != nil {
		return "", "failed to marshal APNs JWT header"
	}
	claims_bytes, cerr := json.marshal(
		APNs_JWT_Claims{iss = team_id, iat = issued_at},
		allocator = context.temp_allocator,
	)
	if cerr != nil {
		return "", "failed to marshal APNs JWT claims"
	}

	h_b64 := base64.encode(hdr_bytes, base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
	p_b64 := base64.encode(claims_bytes, base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
	signing_input := strings.concatenate({h_b64, ".", p_b64}, context.temp_allocator)

	sig_raw: [64]byte
	if !ecdsa.sign_raw(priv_key, .SHA256, transmute([]byte)signing_input, sig_raw[:]) {
		return "", "ECDSA P-256 signing failed"
	}

	s_b64 := base64.encode(sig_raw[:], base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
	return strings.concatenate({signing_input, ".", s_b64}, allocator), ""
}

// Parses an Apple APNs .p8 PEM private key (PKCS#8 "PRIVATE KEY" or SEC1 "EC PRIVATE KEY")
// into a P-256 ecdsa.Private_Key. Also handles literal "\n" escapes common in env vars.
apns_parse_p8_private_key :: proc(pem_input: string) -> (key: ecdsa.Private_Key, err: string) {
	label, der, perr := apns_decode_pem_block(pem_input, context.temp_allocator)
	if perr != "" {
		return {}, perr
	}
	defer if len(der) > 0 {
		crypto.zero_explicit(raw_data(der), len(der))
	}

	switch label {
	case "PRIVATE KEY":
		return apns_parse_pkcs8_ec_p256(der)
	case "EC PRIVATE KEY":
		return apns_parse_sec1_ec_p256(der)
	case:
		return {}, fmt.tprintf("unsupported PEM block type %q (expected PRIVATE KEY or EC PRIVATE KEY)", label)
	}
}

@(private = "file")
apns_decode_pem_block :: proc(
	pem_input: string,
	allocator := context.temp_allocator,
) -> (
	label: string,
	der: []byte,
	err: string,
) {
	// Support literal "\n" / "\r\n" escaped PEM strings commonly injected via .env or Docker secrets.
	normalized := pem_input
	if strings.contains(normalized, "\\n") {
		tmp, _ := strings.replace_all(normalized, "\\r\\n", "\n", context.temp_allocator)
		normalized, _ = strings.replace_all(tmp, "\\n", "\n", context.temp_allocator)
	}

	BEGIN_PREFIX :: "-----BEGIN "
	END_PREFIX :: "-----END "
	SUFFIX :: "-----"

	begin_idx := strings.index(normalized, BEGIN_PREFIX)
	if begin_idx < 0 {
		return "", nil, "invalid PEM: missing BEGIN boundary"
	}
	after_begin := normalized[begin_idx + len(BEGIN_PREFIX):]
	begin_end := strings.index(after_begin, SUFFIX)
	if begin_end < 0 {
		return "", nil, "invalid PEM: malformed BEGIN boundary"
	}
	label = strings.trim_space(after_begin[:begin_end])
	if label == "" {
		return "", nil, "invalid PEM: empty block label"
	}

	body_start := after_begin[begin_end + len(SUFFIX):]
	end_marker := fmt.tprintf("%s%s%s", END_PREFIX, label, SUFFIX)
	end_idx := strings.index(body_start, end_marker)
	if end_idx < 0 {
		return "", nil, "invalid PEM: missing matching END boundary"
	}

	raw_body := body_start[:end_idx]
	cleaned := strings.builder_make(0, len(raw_body), context.temp_allocator)
	for i := 0; i < len(raw_body); i += 1 {
		ch := raw_body[i]
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
			continue
		}
		strings.write_byte(&cleaned, ch)
	}
	b64_str := strings.to_string(cleaned)
	if len(b64_str) == 0 {
		return "", nil, "invalid PEM: empty base64 payload"
	}

	decoded, derr := base64.decode(b64_str, base64.DEC_TABLE, allocator)
	if derr != nil || len(decoded) == 0 {
		return "", nil, "invalid PEM: base64 decode failed"
	}
	return label, decoded, ""
}

@(private = "file")
apns_parse_pkcs8_ec_p256 :: proc(der: []byte) -> (key: ecdsa.Private_Key, err: string) {
	root: asn1.Cursor
	asn1.cursor_init(&root, der)

	pki, serr := asn1.read_sequence(&root)
	if serr != .None || asn1.done(&root) != .None {
		return {}, "invalid PKCS#8 DER: expected top-level SEQUENCE"
	}

	ver, verr := asn1.read_i64(&pki)
	if verr != .None || (ver != 0 && ver != 1) {
		return {}, "invalid PKCS#8 DER: unsupported PrivateKeyInfo version"
	}

	alg_seq, aerr := asn1.read_sequence(&pki)
	if aerr != .None {
		return {}, "invalid PKCS#8 DER: missing privateKeyAlgorithm SEQUENCE"
	}
	alg_oid, oerr := asn1.read_oid(&alg_seq)
	if oerr != .None || !bytes.equal(alg_oid, APNS_OID_EC_PUBLIC_KEY) {
		return {}, "invalid PKCS#8 DER: private key is not an EC key (expected id-ecPublicKey)"
	}
	curve_oid, cerr := asn1.read_oid(&alg_seq)
	if cerr != .None || !bytes.equal(curve_oid, APNS_OID_CURVE_P256) {
		return {}, "invalid PKCS#8 DER: EC key must use curve P-256 (prime256v1)"
	}
	if asn1.done(&alg_seq) != .None {
		return {}, "invalid PKCS#8 DER: trailing bytes in AlgorithmIdentifier"
	}

	ec_der, perr := asn1.read_octet_string(&pki)
	if perr != .None {
		return {}, "invalid PKCS#8 DER: missing privateKey OCTET STRING"
	}

	return apns_parse_sec1_ec_p256(ec_der)
}

@(private = "file")
apns_parse_sec1_ec_p256 :: proc(der: []byte) -> (key: ecdsa.Private_Key, err: string) {
	root: asn1.Cursor
	asn1.cursor_init(&root, der)

	ec_seq, serr := asn1.read_sequence(&root)
	if serr != .None || asn1.done(&root) != .None {
		return {}, "invalid ECPrivateKey DER: expected SEQUENCE"
	}

	ver, verr := asn1.read_i64(&ec_seq)
	if verr != .None || ver != 1 {
		return {}, "invalid ECPrivateKey DER: expected version 1"
	}

	raw_scalar, kerr := asn1.read_octet_string(&ec_seq)
	if kerr != .None || len(raw_scalar) == 0 || len(raw_scalar) > 32 {
		return {}, "invalid ECPrivateKey DER: private scalar must be 1..32 bytes for P-256"
	}

	// If optional [0] EXPLICIT parameters is present, ensure it names P-256.
	if params_cur, has_params, perr := asn1.read_explicit(&ec_seq, 0); perr != .None {
		return {}, "invalid ECPrivateKey DER: malformed parameters tag"
	} else if has_params {
		curve_oid, cerr := asn1.read_oid(&params_cur)
		if cerr != .None || !bytes.equal(curve_oid, APNS_OID_CURVE_P256) {
			return {}, "invalid ECPrivateKey DER: curve must be P-256 (prime256v1)"
		}
	}

	scalar_32: [32]byte
	defer crypto.zero_explicit(&scalar_32, size_of(scalar_32))
	copy(scalar_32[32 - len(raw_scalar):], raw_scalar)

	if !ecdsa.private_key_set_bytes(&key, .SECP256R1, scalar_32[:]) {
		return {}, "invalid ECPrivateKey: scalar out of range for P-256"
	}
	return key, ""
}
