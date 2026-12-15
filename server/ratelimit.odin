package server

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:net"
import "core:strings"
import "core:sync"
import "core:time"

DEFAULT_RATE_LIMIT_AUTH_PER_MIN   :: 30
DEFAULT_RATE_LIMIT_POST_PER_MIN   :: 120
DEFAULT_RATE_LIMIT_UPLOAD_PER_MIN :: 30
DEFAULT_RATE_LIMIT_SEARCH_PER_MIN :: 60
DEFAULT_MAX_UPLOAD_BYTES          :: i64(50 * 1024 * 1024) // 50 MiB (52428800 bytes)

DEFAULT_RATE_BUCKET_STALE_SECS    :: i64(10 * 60) // Evict idle buckets after 10 minutes
DEFAULT_RATE_EVICT_INTERVAL_SECS  :: i64(60)      // Sweep at most once per 60 seconds
MAX_RATE_BUCKETS_BEFORE_EVICT     :: 8192

Rate_Limit_Config :: struct {
	auth_per_min:   int, // per IP/min on /auth/* and /v1/auth/* (0 -> default, <0 -> disabled)
	post_per_min:   int, // per actor/min on POST messages/reactions/channels (0 -> default, <0 -> disabled)
	upload_per_min: int, // per actor/min on POST /v1/channels/:id/uploads (0 -> default, <0 -> disabled)
	search_per_min: int, // per actor/min on GET /v1/workspaces/:id/search (0 -> default, <0 -> disabled)
}

Rate_Bucket :: struct {
	tokens:      f64,
	last_refill: i64, // unix nanoseconds
	last_seen:   i64, // unix nanoseconds
}

Rate_Limiter :: struct {
	mu:                sync.Mutex,
	allocator:         runtime.Allocator,
	buckets:           map[string]Rate_Bucket,
	stale_after_ns:    i64,
	evict_interval_ns: i64,
	last_evict_ns:     i64,
}

rate_limiter_init :: proc(
	rl: ^Rate_Limiter,
	stale_after_secs: i64 = DEFAULT_RATE_BUCKET_STALE_SECS,
	evict_interval_secs: i64 = DEFAULT_RATE_EVICT_INTERVAL_SECS,
	allocator := context.allocator,
) {
	rl.allocator = allocator
	rl.buckets = make(map[string]Rate_Bucket, 64, allocator)
	sa := stale_after_secs if stale_after_secs > 0 else DEFAULT_RATE_BUCKET_STALE_SECS
	ei := evict_interval_secs if evict_interval_secs > 0 else DEFAULT_RATE_EVICT_INTERVAL_SECS
	rl.stale_after_ns = sa * 1_000_000_000
	rl.evict_interval_ns = ei * 1_000_000_000
	rl.last_evict_ns = 0
}

rate_limiter_destroy :: proc(rl: ^Rate_Limiter) {
	sync.mutex_lock(&rl.mu)
	defer sync.mutex_unlock(&rl.mu)

	alloc := rl.allocator if rl.allocator.procedure != nil else context.allocator
	for k in rl.buckets {
		delete(k, alloc)
	}
	delete(rl.buckets)
	rl.buckets = nil
}

@(private)
rate_limiter_evict_locked :: proc(rl: ^Rate_Limiter, now_ns: i64) -> int {
	if len(rl.buckets) == 0 {
		return 0
	}
	stale_after := rl.stale_after_ns if rl.stale_after_ns > 0 else DEFAULT_RATE_BUCKET_STALE_SECS * 1_000_000_000
	alloc := rl.allocator if rl.allocator.procedure != nil else context.allocator

	stale_keys := make([dynamic]string, 0, 16, context.temp_allocator)
	for k, b in rl.buckets {
		if now_ns - b.last_seen >= stale_after {
			append(&stale_keys, k)
		}
	}
	for k in stale_keys {
		delete_key(&rl.buckets, k)
		delete(k, alloc)
	}
	return len(stale_keys)
}

rate_limiter_evict_stale :: proc(rl: ^Rate_Limiter, now_ns: i64 = 0) -> int {
	sync.mutex_lock(&rl.mu)
	defer sync.mutex_unlock(&rl.mu)

	now := now_ns if now_ns > 0 else time.time_to_unix_nano(time.now())
	rl.last_evict_ns = now
	return rate_limiter_evict_locked(rl, now)
}

rate_limiter_bucket_count :: proc(rl: ^Rate_Limiter) -> int {
	sync.mutex_lock(&rl.mu)
	defer sync.mutex_unlock(&rl.mu)
	return len(rl.buckets)
}

// Token-bucket check for `key` at rate `per_min` requests per minute (burst capacity = `per_min`).
// Returns (allowed = true, retry_after = 0) when permitted, or (allowed = false, retry_after >= 1)
// with the whole number of seconds until at least 1 token is available.
// Pass `now_ns == 0` to use the current wall clock.
rate_limiter_allow :: proc(
	rl: ^Rate_Limiter,
	key: string,
	per_min: int,
	now_ns: i64 = 0,
) -> (
	allowed: bool,
	retry_after: int,
) {
	if per_min <= 0 {
		return true, 0
	}

	sync.mutex_lock(&rl.mu)
	defer sync.mutex_unlock(&rl.mu)

	alloc := rl.allocator if rl.allocator.procedure != nil else context.allocator
	if rl.allocator.procedure == nil {
		rl.allocator = alloc
	}
	if rl.stale_after_ns <= 0 {
		rl.stale_after_ns = DEFAULT_RATE_BUCKET_STALE_SECS * 1_000_000_000
	}
	if rl.evict_interval_ns <= 0 {
		rl.evict_interval_ns = DEFAULT_RATE_EVICT_INTERVAL_SECS * 1_000_000_000
	}
	if rl.buckets == nil {
		rl.buckets = make(map[string]Rate_Bucket, 64, alloc)
	}

	now := now_ns if now_ns > 0 else time.time_to_unix_nano(time.now())

	if rl.last_evict_ns == 0 {
		rl.last_evict_ns = now
	} else if now - rl.last_evict_ns >= rl.evict_interval_ns || len(rl.buckets) >= MAX_RATE_BUCKETS_BEFORE_EVICT {
		rate_limiter_evict_locked(rl, now)
		rl.last_evict_ns = now
	}

	capacity := f64(per_min)
	refill_per_sec := capacity / 60.0

	if b := &rl.buckets[key]; b != nil {
		elapsed_ns := now - b.last_refill
		if elapsed_ns < 0 {
			elapsed_ns = 0
		}
		tokens := b.tokens + (f64(elapsed_ns) / 1e9) * refill_per_sec
		if tokens > capacity {
			tokens = capacity
		}
		b.last_refill = now
		b.last_seen = now

		if tokens >= 1.0 {
			b.tokens = tokens - 1.0
			return true, 0
		}

		b.tokens = tokens
		needed := 1.0 - tokens
		secs := int(math.ceil(needed / refill_per_sec))
		if secs < 1 {
			secs = 1
		}
		return false, secs
	}

	owned_key := strings.clone(key, alloc)
	rl.buckets[owned_key] = Rate_Bucket{
		tokens      = capacity - 1.0,
		last_refill = now,
		last_seen   = now,
	}
	return true, 0
}

// Extracts the client IP safely from the leftmost valid IP in X-Forwarded-For,
// falling back to the TCP peer address (`req.remote_addr`).
extract_client_ip :: proc(req: Http_Request, allocator := context.temp_allocator) -> string {
	if xff, ok := req.headers["x-forwarded-for"]; ok && xff != "" {
		first := xff
		if comma := strings.index_byte(xff, ','); comma >= 0 {
			first = xff[:comma]
		}
		candidate := strings.trim_space(first)
		if candidate != "" {
			if addr := net.parse_address(candidate); addr != nil {
				return net.address_to_string(addr, allocator)
			}
		}
	}
	if req.remote_addr != "" {
		if addr := net.parse_address(req.remote_addr); addr != nil {
			return net.address_to_string(addr, allocator)
		}
		return req.remote_addr
	}
	return "unknown"
}

rate_limit_exceeded_response :: proc(retry_after: int) -> Http_Response {
	secs := retry_after if retry_after > 0 else 1
	Err_Body :: struct {
		error:       string `json:"error"`,
		retry_after: int    `json:"retry_after"`,
	}
	resp := json_response(429, Err_Body{error = "rate limit exceeded", retry_after = secs})
	hdrs := make([][2]string, 1, context.temp_allocator)
	hdrs[0] = {"Retry-After", fmt.tprintf("%d", secs)}
	resp.headers = hdrs
	return resp
}

check_rate_limit :: proc(srv: ^Server, key: string, per_min: int) -> (resp: Http_Response, blocked: bool) {
	allowed, retry_after := rate_limiter_allow(&srv.rate_limiter, key, per_min)
	if !allowed {
		return rate_limit_exceeded_response(retry_after), true
	}
	return {}, false
}

check_auth_rate_limit :: proc(srv: ^Server, req: Http_Request) -> (resp: Http_Response, blocked: bool) {
	ip := extract_client_ip(req, context.temp_allocator)
	key := fmt.tprintf("ip:%s:auth", ip)
	return check_rate_limit(srv, key, srv.cfg.rate_limit.auth_per_min)
}

check_actor_rate_limit :: proc(srv: ^Server, actor_id: string, scope: string, per_min: int) -> (resp: Http_Response, blocked: bool) {
	key := fmt.tprintf("actor:%s:%s", actor_id, scope)
	return check_rate_limit(srv, key, per_min)
}
