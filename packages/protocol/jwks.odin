package protocol

import "core:crypto/hash"
import "core:crypto/rsa"
import "core:encoding/base64"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

JWT_Header :: struct {
	alg: string `json:"alg"`,
	typ: string `json:"typ"`,
	kid: string `json:"kid"`,
}

JWK_Entry :: struct {
	kty: string `json:"kty"`,
	kid: string `json:"kid"`,
	use: string `json:"use"`,
	alg: string `json:"alg"`,
	n:   string `json:"n"`,
	e:   string `json:"e"`,
}

JWKS_Doc :: struct {
	keys: []JWK_Entry `json:"keys"`,
}

RS256_Verify_Status :: enum {
	OK,
	Malformed,
	Unsupported_Alg,
	Unknown_Kid,
	Invalid_Signature,
}

pkce_s256_challenge :: proc(verifier: string, allocator := context.temp_allocator) -> string {
	digest: [32]byte
	hash.hash_string_to_buffer(.SHA256, verifier, digest[:])
	return base64.encode(digest[:], base64.ENC_URL_TABLE, allocator, {.No_Padding})
}

parse_jwks :: proc(
	jwks_json: []byte,
	allocator := context.allocator,
) -> (
	keys: map[string]rsa.Public_Key,
	ok: bool,
) {
	doc: JWKS_Doc
	if err := json.unmarshal(jwks_json, &doc, allocator = context.temp_allocator); err != nil {
		return nil, false
	}

	keys = make(map[string]rsa.Public_Key, len(doc.keys), allocator)
	for entry in doc.keys {
		if entry.kty != "RSA" || entry.n == "" || entry.e == "" {
			continue
		}
		if entry.use != "" && entry.use != "sig" {
			continue
		}
		n_bytes, nerr := base64.decode(entry.n, base64.DEC_URL_TABLE, context.temp_allocator)
		e_bytes, eerr := base64.decode(entry.e, base64.DEC_URL_TABLE, context.temp_allocator)
		if nerr != nil || eerr != nil {
			continue
		}
		pub: rsa.Public_Key
		if !rsa.public_key_set_bytes(&pub, n_bytes, e_bytes) {
			continue
		}
		kid := strings.clone(entry.kid, allocator)
		keys[kid] = pub
	}
	return keys, len(keys) > 0
}

verify_rs256_jwt :: proc(
	raw_jwt: string,
	keys: ^map[string]rsa.Public_Key,
	allocator := context.temp_allocator,
) -> (
	header: JWT_Header,
	payload: []byte,
	status: RS256_Verify_Status,
) {
	parts := strings.split(raw_jwt, ".", context.temp_allocator)
	if len(parts) != 3 {
		return {}, nil, .Malformed
	}

	hdr_bytes, herr := base64.decode(parts[0], base64.DEC_URL_TABLE, context.temp_allocator)
	if herr != nil {
		return {}, nil, .Malformed
	}
	if uerr := json.unmarshal(hdr_bytes, &header, allocator = allocator); uerr != nil {
		return {}, nil, .Malformed
	}
	if header.alg != "RS256" {
		return header, nil, .Unsupported_Alg
	}

	sig_bytes, serr := base64.decode(parts[2], base64.DEC_URL_TABLE, context.temp_allocator)
	if serr != nil {
		return header, nil, .Malformed
	}

	pub: rsa.Public_Key
	found := false
	if header.kid != "" {
		if k, ok := keys^[header.kid]; ok {
			pub = k
			found = true
		}
	} else if len(keys^) == 1 {
		for _, k in keys^ {
			pub = k
			found = true
			break
		}
	}
	if !found {
		return header, nil, .Unknown_Kid
	}

	signing_input := strings.concatenate({parts[0], ".", parts[1]}, context.temp_allocator)
	if !rsa.verify_pkcs1(&pub, .SHA256, transmute([]byte)signing_input, sig_bytes) {
		return header, nil, .Invalid_Signature
	}

	pay_bytes, perr := base64.decode(parts[1], base64.DEC_URL_TABLE, allocator)
	if perr != nil {
		return header, nil, .Malformed
	}
	return header, pay_bytes, .OK
}

// Signs an RS256 JWT with an RSA Private_Key (used in OIDC mock-issuer tests).
sign_rs256_jwt :: proc(
	priv_key: ^rsa.Private_Key,
	kid: string,
	typ: string,
	payload_json: string,
	allocator := context.temp_allocator,
) -> (
	token: string,
	ok: bool,
) {
	hdr := JWT_Header{alg = "RS256", typ = typ, kid = kid}
	hdr_bytes, herr := json.marshal(hdr, allocator = context.temp_allocator)
	if herr != nil {
		return "", false
	}

	h_b64 := base64.encode(hdr_bytes, base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
	p_b64 := base64.encode(transmute([]byte)payload_json, base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
	signing_input := strings.concatenate({h_b64, ".", p_b64}, context.temp_allocator)

	sig_buf := make([]byte, rsa.private_key_size(priv_key), context.temp_allocator)
	if !rsa.sign_pkcs1(priv_key, .SHA256, transmute([]byte)signing_input, sig_buf) {
		return "", false
	}
	s_b64 := base64.encode(sig_buf, base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
	return strings.concatenate({signing_input, ".", s_b64}, allocator), true
}

// Exports an RSA Private_Key's public components as a JWKS JSON string (for tests).
export_jwks_json :: proc(
	priv_key: ^rsa.Private_Key,
	kid: string,
	allocator := context.temp_allocator,
) -> (
	jwks_json: string,
	ok: bool,
) {
	n_buf := make([]byte, rsa.private_key_size(priv_key), context.temp_allocator)
	n_len := rsa.private_key_n(priv_key, n_buf)
	e_val := rsa.private_key_e(priv_key)

	e_raw: [4]byte
	endian.put_u32(e_raw[:], .Big, e_val)
	e_slice := e_raw[:]
	for len(e_slice) > 1 && e_slice[0] == 0 {
		e_slice = e_slice[1:]
	}

	n_b64 := base64.encode(n_buf[:n_len], base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
	e_b64 := base64.encode(e_slice, base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})

	doc := JWKS_Doc{
		keys = {
			JWK_Entry{
				kty = "RSA",
				kid = kid,
				use = "sig",
				alg = "RS256",
				n   = n_b64,
				e   = e_b64,
			},
		},
	}
	out, merr := json.marshal(doc, allocator = allocator)
	if merr != nil {
		return "", false
	}
	return string(out), true
}

// RFC 6749 client_secret_basic formatting helper.
form_url_encode :: proc(s: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, len(s) * 2, allocator)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if (c >= 'A' && c <= 'Z') ||
			(c >= 'a' && c <= 'z') ||
			(c >= '0' && c <= '9') ||
			c == '-' ||
			c == '_' ||
			c == '.' ||
			c == '~' {
			strings.write_byte(&b, c)
		} else if c == ' ' {
			strings.write_byte(&b, '+')
		} else {
			fmt.sbprintf(&b, "%%%02X", c)
		}
	}
	return strings.to_string(b)
}
