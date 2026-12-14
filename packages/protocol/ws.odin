package protocol

import "core:crypto/legacy/sha1"
import "core:encoding/base64"
import "core:encoding/endian"
import "core:net"
import "core:strings"

WS_GUID :: "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
WS_MAX_FRAME_BYTES :: 512 * 1024

Ws_Opcode :: enum u8 {
	Continuation = 0x0,
	Text         = 0x1,
	Binary       = 0x2,
	Close        = 0x8,
	Ping         = 0x9,
	Pong         = 0xA,
}

Ws_Frame :: struct {
	fin:     bool,
	opcode:  Ws_Opcode,
	payload: []byte,
}

// RFC 6455 Section 4.2.2 Sec-WebSocket-Accept derivation.
compute_ws_accept :: proc(client_key: string, allocator := context.allocator) -> string {
	trimmed := strings.trim_space(client_key)
	combined := strings.concatenate({trimmed, WS_GUID}, context.temp_allocator)

	ctx: sha1.Context
	sha1.init(&ctx)
	sha1.update(&ctx, transmute([]byte)combined)
	digest: [sha1.DIGEST_SIZE]byte
	sha1.final(&ctx, digest[:])

	return base64.encode(digest[:], base64.ENC_TABLE, allocator)
}

encode_ws_frame :: proc(
	opcode: Ws_Opcode,
	payload: []byte,
	mask_key: Maybe([4]byte) = nil,
	allocator := context.allocator,
) -> []byte {
	plen := len(payload)
	header_len := 2
	if plen >= 126 && plen <= 65535 {
		header_len += 2
	} else if plen > 65535 {
		header_len += 8
	}
	has_mask := mask_key != nil
	if has_mask {
		header_len += 4
	}

	out := make([]byte, header_len + plen, allocator)
	out[0] = 0x80 | u8(opcode)

	mask_bit: u8 = 0x80 if has_mask else 0x00
	offset := 2
	if plen < 126 {
		out[1] = mask_bit | u8(plen)
	} else if plen <= 65535 {
		out[1] = mask_bit | 126
		endian.put_u16(out[2:4], .Big, u16(plen))
		offset = 4
	} else {
		out[1] = mask_bit | 127
		endian.put_u64(out[2:10], .Big, u64(plen))
		offset = 10
	}

	if mk, ok := mask_key.?; ok {
		copy(out[offset:offset + 4], mk[:])
		offset += 4
		for i := 0; i < plen; i += 1 {
			out[offset + i] = payload[i] ~ mk[i & 3]
		}
	} else {
		copy(out[offset:], payload)
	}
	return out
}

decode_ws_frame :: proc(
	data: []byte,
	allocator := context.allocator,
) -> (
	frame: Ws_Frame,
	consumed: int,
	ok: bool,
) {
	if len(data) < 2 {
		return {}, 0, false
	}
	b0 := data[0]
	b1 := data[1]
	fin := (b0 & 0x80) != 0
	opcode := Ws_Opcode(b0 & 0x0F)
	masked := (b1 & 0x80) != 0
	plen_code := u64(b1 & 0x7F)

	offset := 2
	plen := plen_code
	if plen_code == 126 {
		if len(data) < offset + 2 {
			return {}, 0, false
		}
		v, vok := endian.get_u16(data[offset:offset + 2], .Big)
		if !vok {
			return {}, 0, false
		}
		plen = u64(v)
		offset += 2
	} else if plen_code == 127 {
		if len(data) < offset + 8 {
			return {}, 0, false
		}
		v, vok := endian.get_u64(data[offset:offset + 8], .Big)
		if !vok {
			return {}, 0, false
		}
		plen = v
		offset += 8
	}

	if plen > WS_MAX_FRAME_BYTES {
		return {}, 0, false
	}

	mask: [4]byte
	if masked {
		if len(data) < offset + 4 {
			return {}, 0, false
		}
		copy(mask[:], data[offset:offset + 4])
		offset += 4
	}

	total := offset + int(plen)
	if len(data) < total {
		return {}, 0, false
	}

	payload := make([]byte, int(plen), allocator)
	copy(payload, data[offset:total])
	if masked {
		for i := 0; i < len(payload); i += 1 {
			payload[i] ~= mask[i & 3]
		}
	}

	return Ws_Frame{fin = fin, opcode = opcode, payload = payload}, total, true
}

read_exact :: proc(sock: net.TCP_Socket, buf: []byte) -> bool {
	read_total := 0
	for read_total < len(buf) {
		n, err := net.recv_tcp(sock, buf[read_total:])
		if err != nil || n <= 0 {
			return false
		}
		read_total += n
	}
	return true
}

send_all :: proc(sock: net.TCP_Socket, data: []byte) -> bool {
	sent_total := 0
	for sent_total < len(data) {
		n, err := net.send_tcp(sock, data[sent_total:])
		if err != nil || n <= 0 {
			return false
		}
		sent_total += n
	}
	return true
}

read_ws_frame :: proc(
	sock: net.TCP_Socket,
	allocator := context.allocator,
) -> (
	frame: Ws_Frame,
	ok: bool,
) {
	hdr: [2]byte
	if !read_exact(sock, hdr[:]) {
		return {}, false
	}
	fin := (hdr[0] & 0x80) != 0
	opcode := Ws_Opcode(hdr[0] & 0x0F)
	masked := (hdr[1] & 0x80) != 0
	plen_code := u64(hdr[1] & 0x7F)

	plen := plen_code
	if plen_code == 126 {
		ext: [2]byte
		if !read_exact(sock, ext[:]) {
			return {}, false
		}
		v, _ := endian.get_u16(ext[:], .Big)
		plen = u64(v)
	} else if plen_code == 127 {
		ext: [8]byte
		if !read_exact(sock, ext[:]) {
			return {}, false
		}
		v, _ := endian.get_u64(ext[:], .Big)
		plen = v
	}

	if plen > WS_MAX_FRAME_BYTES {
		return {}, false
	}

	mask: [4]byte
	if masked {
		if !read_exact(sock, mask[:]) {
			return {}, false
		}
	}

	payload := make([]byte, int(plen), allocator)
	if plen > 0 {
		if !read_exact(sock, payload) {
			delete(payload, allocator)
			return {}, false
		}
		if masked {
			for i := 0; i < len(payload); i += 1 {
				payload[i] ~= mask[i & 3]
			}
		}
	}

	return Ws_Frame{fin = fin, opcode = opcode, payload = payload}, true
}
