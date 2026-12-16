package protocol

import "core:crypto/hmac"
import "core:encoding/base64"
import "core:encoding/json"
import "core:strings"

LiveKit_Video_Grant :: struct {
	room_join:          bool   `json:"roomJoin"`,
	room:               string `json:"room"`,
	can_publish:        bool   `json:"canPublish"`,
	can_subscribe:      bool   `json:"canSubscribe"`,
	can_publish_data:   bool   `json:"canPublishData"`,
}

LiveKit_Subscriber_Video_Grant :: struct {
	room_join:        bool   `json:"roomJoin"`,
	room:             string `json:"room"`,
	can_publish:      bool   `json:"canPublish"`,
	can_subscribe:    bool   `json:"canSubscribe"`,
	can_publish_data: bool   `json:"canPublishData"`,
	hidden:           bool   `json:"hidden"`,
}

LiveKit_Claims :: struct {
	iss:   string              `json:"iss"`,
	sub:   string              `json:"sub"`,
	name:  string              `json:"name"`,
	nbf:   i64                 `json:"nbf"`,
	exp:   i64                 `json:"exp"`,
	video: LiveKit_Video_Grant `json:"video"`,
}

LiveKit_Subscriber_Claims :: struct {
	iss:   string                         `json:"iss"`,
	sub:   string                         `json:"sub"`,
	name:  string                         `json:"name"`,
	nbf:   i64                            `json:"nbf"`,
	exp:   i64                            `json:"exp"`,
	video: LiveKit_Subscriber_Video_Grant `json:"video"`,
}

@(private)
JWT_HEADER_JSON :: `{"alg":"HS256","typ":"JWT"}`

// Mints a standard LiveKit HS256 Access Token JWT.
mint_livekit_token :: proc(
	api_key: string,
	api_secret: string,
	identity: string,
	display_name: string,
	room: string,
	ttl_seconds: i64 = 3600,
	allocator := context.allocator,
) -> (
	token: string,
	ok: bool,
) {
	now := now_unix()
	claims := LiveKit_Claims{
		iss = api_key,
		sub = identity,
		name = display_name,
		nbf = now - 5,
		exp = now + ttl_seconds,
		video = LiveKit_Video_Grant{
			room_join        = true,
			room             = room,
			can_publish      = true,
			can_subscribe    = true,
			can_publish_data = true,
		},
	}

	payload_bytes, merr := json.marshal(claims, allocator = context.temp_allocator)
	if merr != nil {
		return "", false
	}

	header_b64 := base64.encode(
		transmute([]byte)string(JWT_HEADER_JSON),
		base64.ENC_URL_TABLE,
		context.temp_allocator,
		{.No_Padding},
	)
	payload_b64 := base64.encode(
		payload_bytes,
		base64.ENC_URL_TABLE,
		context.temp_allocator,
		{.No_Padding},
	)

	signing_input := strings.concatenate({header_b64, ".", payload_b64}, context.temp_allocator)

	sig: [32]byte
	hmac.sum(.SHA256, sig[:], transmute([]byte)signing_input, transmute([]byte)api_secret)

	sig_b64 := base64.encode(
		sig[:],
		base64.ENC_URL_TABLE,
		context.temp_allocator,
		{.No_Padding},
	)

	return strings.concatenate({signing_input, ".", sig_b64}, allocator), true
}

// Mints a hidden, subscribe-only LiveKit HS256 Access Token JWT for the STT bridge worker.
mint_livekit_subscriber_token :: proc(
	api_key: string,
	api_secret: string,
	identity: string,
	display_name: string,
	room: string,
	ttl_seconds: i64 = 3600,
	allocator := context.allocator,
) -> (
	token: string,
	ok: bool,
) {
	now := now_unix()
	claims := LiveKit_Subscriber_Claims{
		iss = api_key,
		sub = identity,
		name = display_name,
		nbf = now - 5,
		exp = now + ttl_seconds,
		video = LiveKit_Subscriber_Video_Grant{
			room_join        = true,
			room             = room,
			can_publish      = false,
			can_subscribe    = true,
			can_publish_data = false,
			hidden           = true,
		},
	}

	payload_bytes, merr := json.marshal(claims, allocator = context.temp_allocator)
	if merr != nil {
		return "", false
	}

	header_b64 := base64.encode(
		transmute([]byte)string(JWT_HEADER_JSON),
		base64.ENC_URL_TABLE,
		context.temp_allocator,
		{.No_Padding},
	)
	payload_b64 := base64.encode(
		payload_bytes,
		base64.ENC_URL_TABLE,
		context.temp_allocator,
		{.No_Padding},
	)

	signing_input := strings.concatenate({header_b64, ".", payload_b64}, context.temp_allocator)

	sig: [32]byte
	hmac.sum(.SHA256, sig[:], transmute([]byte)signing_input, transmute([]byte)api_secret)

	sig_b64 := base64.encode(
		sig[:],
		base64.ENC_URL_TABLE,
		context.temp_allocator,
		{.No_Padding},
	)

	return strings.concatenate({signing_input, ".", sig_b64}, allocator), true
}

verify_hs256_jwt :: proc(token: string, secret: string) -> bool {
	parts := strings.split(token, ".", context.temp_allocator)
	if len(parts) != 3 {
		return false
	}
	signing_input := strings.concatenate({parts[0], ".", parts[1]}, context.temp_allocator)
	sig_bytes, derr := base64.decode(parts[2], base64.DEC_URL_TABLE, context.temp_allocator)
	if derr != nil || len(sig_bytes) != 32 {
		return false
	}
	return hmac.verify(.SHA256, sig_bytes, transmute([]byte)signing_input, transmute([]byte)secret)
}
