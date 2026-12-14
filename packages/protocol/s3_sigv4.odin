package protocol

import "core:crypto/hash"
import "core:crypto/hmac"
import "core:encoding/hex"
import "core:fmt"
import "core:strings"
import "core:time"

S3_Config :: struct {
	endpoint:   string, // e.g. "http://127.0.0.1:9000"
	bucket:     string, // e.g. "awen-media"
	region:     string, // e.g. "us-east-1"
	access_key: string,
	secret_key: string,
}

@(private)
uri_encode :: proc(s: string, encode_slash: bool, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, len(s) * 2, allocator)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		unreserved :=
			(c >= 'A' && c <= 'Z') ||
			(c >= 'a' && c <= 'z') ||
			(c >= '0' && c <= '9') ||
			c == '-' ||
			c == '_' ||
			c == '.' ||
			c == '~'
		if unreserved || (!encode_slash && c == '/') {
			strings.write_byte(&b, c)
		} else {
			fmt.sbprintf(&b, "%%%02X", c)
		}
	}
	return strings.to_string(b)
}

@(private)
hmac_sha256_bytes :: proc(key: []byte, msg: string) -> [32]byte {
	out: [32]byte
	hmac.sum(.SHA256, out[:], transmute([]byte)msg, key)
	return out
}

@(private)
sha256_hex :: proc(data: string, allocator := context.temp_allocator) -> string {
	digest: [32]byte
	hash.hash_string_to_buffer(.SHA256, data, digest[:])
	enc := hex.encode(digest[:], context.temp_allocator)
	return strings.to_lower(string(enc), allocator)
}

@(private)
parse_endpoint_scheme_host :: proc(endpoint: string) -> (scheme: string, host: string) {
	trimmed := strings.trim_right(endpoint, "/")
	if strings.has_prefix(trimmed, "https://") {
		rest := trimmed[8:]
		if slash := strings.index_byte(rest, '/'); slash >= 0 {
			rest = rest[:slash]
		}
		return "https", rest
	}
	if strings.has_prefix(trimmed, "http://") {
		rest := trimmed[7:]
		if slash := strings.index_byte(rest, '/'); slash >= 0 {
			rest = rest[:slash]
		}
		return "http", rest
	}
	return "http", trimmed
}

// Presigns a path-style S3/MinIO/R2 URL using AWS Signature Version 4 (UNSIGNED-PAYLOAD).
presign_s3_url :: proc(
	cfg: S3_Config,
	method: string,
	object_key: string,
	expires_seconds: i64 = 900,
	now_time := time.Time{},
	allocator := context.allocator,
) -> string {
	t := now_time
	if t._nsec == 0 {
		t = time.now()
	}
	year, month, day := time.date(t)
	hour, min, sec := time.clock_from_time(t)

	date_stamp := fmt.tprintf("%04d%02d%02d", year, int(month), day)
	amz_date := fmt.tprintf("%sT%02d%02d%02dZ", date_stamp, hour, min, sec)

	scheme, host := parse_endpoint_scheme_host(cfg.endpoint)
	clean_key := strings.trim_left(object_key, "/")
	raw_path := fmt.tprintf("/%s/%s", cfg.bucket, clean_key)
	canonical_uri := uri_encode(raw_path, false, context.temp_allocator)

	credential_scope := fmt.tprintf("%s/%s/s3/aws4_request", date_stamp, cfg.region)
	credential_encoded := uri_encode(
		fmt.tprintf("%s/%s", cfg.access_key, credential_scope),
		true,
		context.temp_allocator,
	)

	// Query params MUST be sorted lexicographically by parameter name.
	canonical_query := fmt.tprintf(
		"X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=%s&X-Amz-Date=%s&X-Amz-Expires=%d&X-Amz-SignedHeaders=host",
		credential_encoded,
		amz_date,
		expires_seconds,
	)

	canonical_headers := fmt.tprintf("host:%s\n", host)
	canonical_request := fmt.tprintf(
		"%s\n%s\n%s\n%s\nhost\nUNSIGNED-PAYLOAD",
		method,
		canonical_uri,
		canonical_query,
		canonical_headers,
	)

	req_hash := sha256_hex(canonical_request, context.temp_allocator)
	string_to_sign := fmt.tprintf("AWS4-HMAC-SHA256\n%s\n%s\n%s", amz_date, credential_scope, req_hash)

	k_secret := strings.concatenate({"AWS4", cfg.secret_key}, context.temp_allocator)
	k_date := hmac_sha256_bytes(transmute([]byte)k_secret, date_stamp)
	k_region := hmac_sha256_bytes(k_date[:], cfg.region)
	k_service := hmac_sha256_bytes(k_region[:], "s3")
	k_signing := hmac_sha256_bytes(k_service[:], "aws4_request")
	sig := hmac_sha256_bytes(k_signing[:], string_to_sign)

	sig_hex := strings.to_lower(string(hex.encode(sig[:], context.temp_allocator)), context.temp_allocator)

	return fmt.aprintf(
		"%s://%s%s?%s&X-Amz-Signature=%s",
		scheme,
		host,
		canonical_uri,
		canonical_query,
		sig_hex,
		allocator = allocator,
	)
}
