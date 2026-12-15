package server

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

import "awen:protocol"

env_or :: proc(key, fallback: string) -> string {
	val, ok := os.lookup_env(key, context.allocator)
	if !ok || val == "" {
		return fallback
	}
	return val
}

env_bool :: proc(key: string, fallback: bool) -> bool {
	v := strings.to_lower(env_or(key, ""), context.temp_allocator)
	if v == "true" || v == "1" || v == "yes" {
		return true
	}
	if v == "false" || v == "0" || v == "no" {
		return false
	}
	return fallback
}

main :: proc() {
	port := 8080
	if p_str := env_or("AWEN_PORT", "8080"); p_str != "" {
		if parsed, ok := strconv.parse_int(p_str); ok && parsed > 0 {
			port = parsed
		}
	}

	recheck_secs: i64 = DEFAULT_ORG_RECHECK_SECS
	if r_str := env_or("AWEN_ORG_RECHECK_SECS", ""); r_str != "" {
		if parsed, ok := strconv.parse_i64(r_str); ok && parsed > 0 {
			recheck_secs = parsed
		}
	}

	storage_report_secs: i64 = DEFAULT_STORAGE_REPORT_SECS
	if s_str := env_or("AWEN_STORAGE_REPORT_SECS", ""); s_str != "" {
		if parsed, ok := strconv.parse_i64(s_str); ok && parsed >= 0 {
			storage_report_secs = parsed
		}
	}

	cfg := Config{
		host                = env_or("AWEN_HOST", "127.0.0.1"),
		port                = port,
		public_url          = env_or("AWEN_PUBLIC_URL", ""),
		auth_mode           = env_or("AWEN_AUTH_MODE", "local"),
		oidc_issuer         = env_or("AWEN_OIDC_ISSUER", ""),
		oidc_client_id      = env_or("AWEN_OIDC_CLIENT_ID", ""),
		oidc_client_secret  = env_or("AWEN_OIDC_CLIENT_SECRET", ""),
		visioffice_orgs     = env_bool("AWEN_VISIOFFICE_ORGS", false),
		org_recheck_secs    = recheck_secs,
		storage_report_secs = storage_report_secs,
		cookie_prefix      = env_or("AWEN_COOKIE_PREFIX", "awen"),
		static_dir         = env_or("AWEN_STATIC_DIR", ""),
		database_url       = env_or("AWEN_DATABASE_URL", ""),
		livekit_url        = env_or("AWEN_LIVEKIT_URL", "ws://localhost:7880"),
		livekit_api_key    = env_or("AWEN_LIVEKIT_API_KEY", "awen_dev_key"),
		livekit_api_secret = env_or("AWEN_LIVEKIT_API_SECRET", "awen_dev_secret_change_in_production_32chars"),
		s3 = protocol.S3_Config{
			endpoint   = env_or("AWEN_S3_ENDPOINT", "http://127.0.0.1:9000"),
			bucket     = env_or("AWEN_S3_BUCKET", "awen-media"),
			region     = env_or("AWEN_S3_REGION", "us-east-1"),
			access_key = env_or("AWEN_S3_ACCESS_KEY", "awen"),
			secret_key = env_or("AWEN_S3_SECRET_KEY", "awen_dev_password"),
		},
		push = Push_Config{
			webhook_url           = env_or("AWEN_PUSH_WEBHOOK_URL", ""),
			webhook_secret        = env_or("AWEN_PUSH_WEBHOOK_SECRET", ""),
			apns_topic            = env_or("AWEN_APNS_TOPIC", "app.visioffice.awen"),
			apns_bearer_token     = env_or("AWEN_APNS_BEARER_TOKEN", ""),
			apns_key_id           = env_or("AWEN_APNS_KEY_ID", ""),
			apns_team_id          = env_or("AWEN_APNS_TEAM_ID", ""),
			apns_private_key      = env_or("AWEN_APNS_PRIVATE_KEY", ""),
			apns_private_key_path = env_or("AWEN_APNS_PRIVATE_KEY_PATH", ""),
			apns_sandbox          = env_bool("AWEN_APNS_SANDBOX", false),
			fcm_project_id        = env_or("AWEN_FCM_PROJECT_ID", ""),
			fcm_bearer_token      = env_or("AWEN_FCM_BEARER_TOKEN", ""),
		},
		disable_unfurl_fetch = env_bool("AWEN_DISABLE_UNFURL_FETCH", false),
	}

	srv: Server
	if err := server_init(&srv, cfg); err != "" {
		fmt.eprintf("awen-server failed to start: %s\n", err)
		os.exit(1)
	}

	mode := "postgres" if cfg.database_url != "" else "in-memory"
	fmt.printf(
		"awen-server listening on http://%s:%d (public=%s, auth=%s, store=%s, livekit=%s)\n",
		cfg.host,
		srv.bound_port,
		srv.cfg.public_url,
		srv.cfg.auth_mode,
		mode,
		cfg.livekit_url,
	)
	server_run_blocking(&srv)
}
