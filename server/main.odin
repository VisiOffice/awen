package server

import "core:fmt"
import "core:os"
import "core:strconv"

env_or :: proc(key, fallback: string) -> string {
	val, ok := os.lookup_env(key, context.allocator)
	if !ok || val == "" {
		return fallback
	}
	return val
}

main :: proc() {
	port := 8080
	if p_str := env_or("AWEN_PORT", "8080"); p_str != "" {
		if parsed, ok := strconv.parse_int(p_str); ok && parsed > 0 {
			port = parsed
		}
	}

	cfg := Config{
		host               = env_or("AWEN_HOST", "127.0.0.1"),
		port               = port,
		database_url       = env_or("AWEN_DATABASE_URL", ""),
		livekit_url        = env_or("AWEN_LIVEKIT_URL", "ws://localhost:7880"),
		livekit_api_key    = env_or("AWEN_LIVEKIT_API_KEY", "awen_dev_key"),
		livekit_api_secret = env_or("AWEN_LIVEKIT_API_SECRET", "awen_dev_secret_change_in_production_32chars"),
	}

	srv: Server
	if err := server_init(&srv, cfg); err != "" {
		fmt.eprintf("awen-server failed to start: %s\n", err)
		os.exit(1)
	}

	mode := "postgres" if cfg.database_url != "" else "in-memory"
	fmt.printf("awen-server listening on http://%s:%d (store=%s, livekit=%s)\n", cfg.host, srv.bound_port, mode, cfg.livekit_url)
	server_run_blocking(&srv)
}
