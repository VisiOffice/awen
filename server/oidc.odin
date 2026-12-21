package server

import "core:crypto/rsa"
import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

import "awen:httpclient"
import "awen:protocol"

BACKCHANNEL_LOGOUT_EVENT :: "http://schemas.openid.net/event/backchannel-logout"
LOGOUT_TOKEN_SKEW_SECS :: 30
LOGOUT_TOKEN_MAX_AGE_SECS :: 600
MAX_SEEN_JTIS :: 10000
MAX_LOGOUT_BODY_BYTES :: 64 * 1024
OIDC_TXN_TTL_SECS :: 600
DEFAULT_SESSION_TTL_SECS :: 12 * 3600
DEFAULT_ORG_RECHECK_SECS :: 600

OIDC_Discovery :: struct {
	issuer:                 string `json:"issuer"`,
	authorization_endpoint: string `json:"authorization_endpoint"`,
	token_endpoint:         string `json:"token_endpoint"`,
	jwks_uri:               string `json:"jwks_uri"`,
	userinfo_endpoint:      string `json:"userinfo_endpoint"`,
	end_session_endpoint:   string `json:"end_session_endpoint"`,
}

OIDC_Transaction :: struct {
	id_hash:       string,
	state:         string,
	nonce:         string,
	pkce_verifier: string,
	return_path:   string,
	is_native:     bool,
	native_uri:    string,
	max_age:       i64,
	expires_at:    i64,
}

OIDC_Manager :: struct {
	mu:                  sync.Mutex,
	enabled:             bool,
	discovery_loaded:    bool,
	discovery:           OIDC_Discovery,
	jwks_keys:           map[string]rsa.Public_Key,
	last_jwks_fetch:     i64,
	txns:                map[string]OIDC_Transaction, // key: sha256(raw_txn_cookie)
	seen_jtis:           map[string]i64,              // jti -> expiry unix sec
	org_recheck_secs:    i64,
}

oidc_init :: proc(m: ^OIDC_Manager, cfg: Config) -> string {
	m.jwks_keys = make(map[string]rsa.Public_Key)
	m.txns = make(map[string]OIDC_Transaction)
	m.seen_jtis = make(map[string]i64)
	m.org_recheck_secs = cfg.org_recheck_secs if cfg.org_recheck_secs > 0 else DEFAULT_ORG_RECHECK_SECS

	if cfg.auth_mode != "oidc" {
		m.enabled = false
		return ""
	}
	if cfg.oidc_issuer == "" || cfg.oidc_client_id == "" || cfg.oidc_client_secret == "" {
		return "AWEN_AUTH_MODE=oidc requires AWEN_OIDC_ISSUER, AWEN_OIDC_CLIENT_ID, and AWEN_OIDC_CLIENT_SECRET"
	}
	m.enabled = true

	if err := oidc_load_discovery(m, cfg.oidc_issuer); err != "" {
		return fmt.aprintf("OIDC discovery failed: %s", err)
	}
	if err := oidc_refresh_jwks(m); err != "" {
		return fmt.aprintf("OIDC JWKS fetch failed: %s", err)
	}
	return ""
}

oidc_destroy :: proc(m: ^OIDC_Manager) {
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)
	delete(m.jwks_keys)
	delete(m.txns)
	delete(m.seen_jtis)
}

oidc_load_discovery :: proc(m: ^OIDC_Manager, expected_issuer: string) -> string {
	url := fmt.tprintf("%s/.well-known/openid-configuration", strings.trim_right(expected_issuer, "/"))
	resp := httpclient.get(url, {"Accept: application/json"}, 10, context.temp_allocator)
	if resp.err != "" {
		return resp.err
	}
	if resp.status != 200 {
		return fmt.tprintf("discovery returned HTTP %d", resp.status)
	}
	doc: OIDC_Discovery
	if uerr := json.unmarshal(transmute([]byte)resp.body, &doc, allocator = context.allocator); uerr != nil {
		return "discovery JSON invalid"
	}
	// Exact issuer comparison per OIDC spec & webauth contract.
	if doc.issuer != expected_issuer {
		return fmt.tprintf("discovery issuer mismatch: got %q expected %q", doc.issuer, expected_issuer)
	}
	if doc.authorization_endpoint == "" || doc.token_endpoint == "" || doc.jwks_uri == "" {
		return "discovery missing required endpoints"
	}
	sync.mutex_lock(&m.mu)
	m.discovery = doc
	m.discovery_loaded = true
	sync.mutex_unlock(&m.mu)
	return ""
}

oidc_refresh_jwks :: proc(m: ^OIDC_Manager) -> string {
	sync.mutex_lock(&m.mu)
	jwks_uri := m.discovery.jwks_uri
	sync.mutex_unlock(&m.mu)
	if jwks_uri == "" {
		return "jwks_uri not configured"
	}

	resp := httpclient.get(jwks_uri, {"Accept: application/json"}, 10, context.temp_allocator)
	if resp.err != "" {
		return resp.err
	}
	if resp.status != 200 {
		return fmt.tprintf("jwks returned HTTP %d", resp.status)
	}

	parsed, ok := protocol.parse_jwks(transmute([]byte)resp.body, context.allocator)
	if !ok {
		return "no valid RSA signing keys in JWKS"
	}

	sync.mutex_lock(&m.mu)
	delete(m.jwks_keys)
	m.jwks_keys = parsed
	m.last_jwks_fetch = protocol.now_unix()
	sync.mutex_unlock(&m.mu)
	return ""
}

@(private)
oidc_verify_rs256 :: proc(
	m: ^OIDC_Manager,
	raw_jwt: string,
	allocator := context.temp_allocator,
) -> (
	header: protocol.JWT_Header,
	payload: []byte,
	ok: bool,
) {
	sync.mutex_lock(&m.mu)
	hdr, pay, st := protocol.verify_rs256_jwt(raw_jwt, &m.jwks_keys, allocator)
	sync.mutex_unlock(&m.mu)

	if st == .Unknown_Kid {
		// Refetch JWKS once on unknown kid (handles key rotation seamlessly), but at most
		// once per JWKS_REFETCH_MIN_SECS so tokens with made-up kids can't force a fetch
		// on every request.
		sync.mutex_lock(&m.mu)
		recently := m.last_jwks_fetch > 0 && protocol.now_unix() - m.last_jwks_fetch < JWKS_REFETCH_MIN_SECS
		sync.mutex_unlock(&m.mu)
		if recently {
			return hdr, pay, false
		}
		if err := oidc_refresh_jwks(m); err == "" {
			sync.mutex_lock(&m.mu)
			hdr, pay, st = protocol.verify_rs256_jwt(raw_jwt, &m.jwks_keys, allocator)
			sync.mutex_unlock(&m.mu)
		}
	}
	return hdr, pay, st == .OK
}

JWKS_REFETCH_MIN_SECS :: 30

@(private)
cookie_is_https :: proc(cfg: Config) -> bool {
	return strings.has_prefix(cfg.public_url, "https://")
}

session_cookie_name :: proc(cfg: Config, allocator := context.temp_allocator) -> string {
	prefix := cfg.cookie_prefix if cfg.cookie_prefix != "" else "awen"
	if cookie_is_https(cfg) {
		return fmt.aprintf("__Host-%s_session", prefix, allocator = allocator)
	}
	return fmt.aprintf("%s_session", prefix, allocator = allocator)
}

@(private)
signin_cookie_name :: proc(cfg: Config, allocator := context.temp_allocator) -> string {
	prefix := cfg.cookie_prefix if cfg.cookie_prefix != "" else "awen"
	if cookie_is_https(cfg) {
		return fmt.aprintf("__Host-%s_signin", prefix, allocator = allocator)
	}
	return fmt.aprintf("%s_signin", prefix, allocator = allocator)
}

@(private)
build_set_cookie :: proc(cfg: Config, name, value: string, max_age_secs: int, allocator := context.temp_allocator) -> string {
	secure := "; Secure" if cookie_is_https(cfg) else ""
	// Host-only (no Domain attribute), HttpOnly, SameSite=Lax, Path=/
	return fmt.aprintf("%s=%s; Path=/; HttpOnly; SameSite=Lax; Max-Age=%d%s", name, value, max_age_secs, secure, allocator = allocator)
}

@(private)
safe_return_path :: proc(raw: string) -> string {
	if raw == "" || !strings.has_prefix(raw, "/") || strings.has_prefix(raw, "//") || strings.has_prefix(raw, "/\\") {
		return "/"
	}
	for i := 0; i < len(raw); i += 1 {
		if raw[i] < 0x20 || raw[i] == 0x7F {
			return "/"
		}
	}
	return raw
}

@(private)
callback_redirect_uri :: proc(cfg: Config, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/auth/callback", strings.trim_right(cfg.public_url, "/"), allocator = allocator)
}

// Signs out at Accounts through the end_session_endpoint from discovery, falling
// back to the issuer's /oidc/signout if discovery does not publish one.
@(private)
suite_signout_url :: proc(srv: ^Server, allocator := context.temp_allocator) -> string {
	cfg := srv.cfg
	sync.mutex_lock(&srv.oidc.mu)
	endpoint := srv.oidc.discovery.end_session_endpoint
	sync.mutex_unlock(&srv.oidc.mu)
	if endpoint == "" {
		endpoint = fmt.tprintf("%s/oidc/signout", strings.trim_right(cfg.oidc_issuer, "/"))
	}
	sep := "&" if strings.contains(endpoint, "?") else "?"
	ret := fmt.tprintf("%s/", strings.trim_right(cfg.public_url, "/"))
	return fmt.aprintf(
		"%s%sclient_id=%s&return_to=%s",
		endpoint,
		sep,
		protocol.form_url_encode(cfg.oidc_client_id),
		protocol.form_url_encode(ret),
		allocator = allocator,
	)
}

// Pages on accounts.visioffice.app that Awen links to instead of having its own.
accounts_signup_url :: proc(cfg: Config, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/signup", strings.trim_right(cfg.oidc_issuer, "/"), allocator = allocator)
}
accounts_settings_url :: proc(cfg: Config, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/settings", strings.trim_right(cfg.oidc_issuer, "/"), allocator = allocator)
}
accounts_admin_url :: proc(cfg: Config, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/admin", strings.trim_right(cfg.oidc_issuer, "/"), allocator = allocator)
}

@(private)
format_iso8601_utc :: proc(unix_sec: i64, allocator := context.temp_allocator) -> string {
	t := time.unix(unix_sec, 0)
	y, mo, d := time.date(t)
	h, mi, s := time.clock_from_time(t)
	return fmt.aprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", y, int(mo), d, h, mi, s, allocator = allocator)
}

// GET /auth/login & GET /auth/signup
handle_auth_login :: proc(srv: ^Server, req: Http_Request, is_signup: bool) -> Http_Response {
	if !srv.oidc.enabled {
		return json_error(404, "OIDC auth is not enabled (AWEN_AUTH_MODE=local)")
	}
	// Accounts owns sign-up (Visi is invite-only); Awen only sends people there.
	if is_signup {
		hdrs := make([][2]string, 2, context.temp_allocator)
		hdrs[0] = {"Location", accounts_signup_url(srv.cfg)}
		hdrs[1] = {"Cache-Control", "no-store"}
		return Http_Response{status = 302, content_type = "text/plain; charset=utf-8", body = "Redirecting...", headers = hdrs}
	}

	ret := query_param(req.query, "return")
	if ret == "" {
		ret = query_param(req.query, "return_to")
	}
	safe_ret := safe_return_path(ret)

	client_mode := query_param(req.query, "client")
	is_native := client_mode == "native"
	native_uri := query_param(req.query, "native_redirect")
	if is_native && native_uri == "" {
		native_uri = "awen://auth/callback"
	}

	prompt := query_param(req.query, "prompt")
	max_age_str := query_param(req.query, "max_age")
	max_age: i64 = -1
	if max_age_str != "" {
		if v, ok := strconv.parse_i64(max_age_str); ok && v >= 0 {
			max_age = v
		}
	}

	verifier := protocol.random_hex(32, context.temp_allocator)
	challenge := protocol.pkce_s256_challenge(verifier, context.temp_allocator)
	state := protocol.random_hex(24, context.temp_allocator)
	nonce := protocol.random_hex(24, context.temp_allocator)
	raw_txn_cookie := protocol.random_hex(24, context.temp_allocator)
	txn_hash := protocol.hash_token(raw_txn_cookie)

	now := protocol.now_unix()
	txn := OIDC_Transaction{
		id_hash       = txn_hash,
		state         = strings.clone(state),
		nonce         = strings.clone(nonce),
		pkce_verifier = strings.clone(verifier),
		return_path   = strings.clone(safe_ret),
		is_native     = is_native,
		native_uri    = strings.clone(native_uri),
		max_age       = max_age,
		expires_at    = now + OIDC_TXN_TTL_SECS,
	}

	sync.mutex_lock(&srv.oidc.mu)
	// Prune expired transactions.
	for k, existing in srv.oidc.txns {
		if existing.expires_at <= now {
			delete_key(&srv.oidc.txns, k)
		}
	}
	srv.oidc.txns[txn_hash] = txn
	auth_endpoint := srv.oidc.discovery.authorization_endpoint
	sync.mutex_unlock(&srv.oidc.mu)

	redir_uri := callback_redirect_uri(srv.cfg)
	b := strings.builder_make(0, 512, context.temp_allocator)
	fmt.sbprintf(
		&b,
		"%s?response_type=code&client_id=%s&redirect_uri=%s&scope=%s&state=%s&nonce=%s&code_challenge=%s&code_challenge_method=S256",
		auth_endpoint,
		protocol.form_url_encode(srv.cfg.oidc_client_id),
		protocol.form_url_encode(redir_uri),
		protocol.form_url_encode("openid email profile"),
		protocol.form_url_encode(state),
		protocol.form_url_encode(nonce),
		protocol.form_url_encode(challenge),
	)
	if prompt == "login" {
		strings.write_string(&b, "&prompt=login")
	}
	if max_age >= 0 {
		fmt.sbprintf(&b, "&max_age=%d", max_age)
	}

	hdrs := make([][2]string, 3, context.temp_allocator)
	hdrs[0] = {"Location", strings.to_string(b)}
	hdrs[1] = {"Cache-Control", "no-store"}
	hdrs[2] = {"Set-Cookie", build_set_cookie(srv.cfg, signin_cookie_name(srv.cfg), raw_txn_cookie, OIDC_TXN_TTL_SECS)}

	return Http_Response{status = 302, content_type = "text/plain; charset=utf-8", body = "Redirecting...", headers = hdrs}
}

@(private)
claim_string :: proc(obj: json.Object, key: string) -> string {
	if v, ok := obj[key]; ok {
		if s, sok := v.(json.String); sok {
			return s
		}
	}
	return ""
}

@(private)
claim_i64 :: proc(obj: json.Object, key: string) -> (i64, bool) {
	if v, ok := obj[key]; ok {
		switch x in v {
		case json.Integer:
			return i64(x), true
		case json.Float:
			return i64(x), true
		case json.Null, json.Boolean, json.String, json.Array, json.Object:
			return 0, false
		}
	}
	return 0, false
}

@(private)
claim_bool :: proc(obj: json.Object, key: string) -> (bool, bool) {
	if v, ok := obj[key]; ok {
		if b, bok := v.(json.Boolean); bok {
			return b, true
		}
	}
	return false, false
}

@(private)
claim_aud_contains :: proc(obj: json.Object, target: string) -> bool {
	v, ok := obj["aud"]
	if !ok {
		return false
	}
	#partial switch x in v {
	case json.String:
		return x == target
	case json.Array:
		for item in x {
			if s, sok := item.(json.String); sok && s == target {
				return true
			}
		}
	}
	return false
}

@(private)
failed_signin_redirect :: proc(srv: ^Server) -> Http_Response {
	hdrs := make([][2]string, 3, context.temp_allocator)
	hdrs[0] = {"Location", "/?signin=failed"}
	hdrs[1] = {"Cache-Control", "no-store"}
	hdrs[2] = {"Set-Cookie", build_set_cookie(srv.cfg, signin_cookie_name(srv.cfg), "", 0)}
	return Http_Response{status = 302, content_type = "text/plain; charset=utf-8", body = "Sign-in failed", headers = hdrs}
}

// GET /auth/callback
handle_auth_callback :: proc(srv: ^Server, req: Http_Request) -> Http_Response {
	if !srv.oidc.enabled {
		return json_error(404, "OIDC auth is not enabled")
	}

	if err_param := query_param(req.query, "error"); err_param != "" {
		return failed_signin_redirect(srv)
	}

	// RFC 9207: verify iss query param equals exact configured issuer.
	iss_param := query_param(req.query, "iss")
	if iss_param != srv.cfg.oidc_issuer {
		return failed_signin_redirect(srv)
	}

	code := query_param(req.query, "code")
	state := query_param(req.query, "state")
	raw_txn := get_cookie(req, signin_cookie_name(srv.cfg))
	if code == "" || state == "" || raw_txn == "" {
		return failed_signin_redirect(srv)
	}

	txn_hash := protocol.hash_token(raw_txn, context.temp_allocator)
	now := protocol.now_unix()

	sync.mutex_lock(&srv.oidc.mu)
	txn, has_txn := srv.oidc.txns[txn_hash]
	if has_txn {
		delete_key(&srv.oidc.txns, txn_hash)
	}
	token_endpoint := srv.oidc.discovery.token_endpoint
	sync.mutex_unlock(&srv.oidc.mu)

	if !has_txn || txn.expires_at <= now || txn.state != state {
		return failed_signin_redirect(srv)
	}

	// Redeem code at token endpoint using HTTP Basic (client_secret_basic).
	redir_uri := callback_redirect_uri(srv.cfg)
	form_body := fmt.tprintf(
		"grant_type=authorization_code&code=%s&redirect_uri=%s&code_verifier=%s",
		protocol.form_url_encode(code),
		protocol.form_url_encode(redir_uri),
		protocol.form_url_encode(txn.pkce_verifier),
	)
	basic_hdr := httpclient.basic_auth_header(
		protocol.form_url_encode(srv.cfg.oidc_client_id),
		protocol.form_url_encode(srv.cfg.oidc_client_secret),
	)
	tok_resp := httpclient.post(
		token_endpoint,
		form_body,
		{basic_hdr, "Content-Type: application/x-www-form-urlencoded", "Accept: application/json"},
		10,
		context.temp_allocator,
	)
	if tok_resp.err != "" || tok_resp.status != 200 {
		return failed_signin_redirect(srv)
	}

	Token_Body :: struct {
		id_token: string `json:"id_token"`,
	}
	tb: Token_Body
	if uerr := json.unmarshal(transmute([]byte)tok_resp.body, &tb, allocator = context.temp_allocator); uerr != nil || tb.id_token == "" {
		return failed_signin_redirect(srv)
	}

	// Verify RS256 ID token against /oidc/jwks.
	_, pay_bytes, sig_ok := oidc_verify_rs256(&srv.oidc, tb.id_token, context.temp_allocator)
	if !sig_ok {
		return failed_signin_redirect(srv)
	}

	val, perr := json.parse(pay_bytes, allocator = context.temp_allocator)
	if perr != .None {
		return failed_signin_redirect(srv)
	}
	claims, is_obj := val.(json.Object)
	if !is_obj {
		return failed_signin_redirect(srv)
	}

	// Strict OIDC ID token claim validation.
	iss := claim_string(claims, "iss")
	sub := claim_string(claims, "sub")
	nonce := claim_string(claims, "nonce")
	email := claim_string(claims, "email")
	email_verified, ev_ok := claim_bool(claims, "email_verified")
	name := claim_string(claims, "name")
	sid := claim_string(claims, "sid")
	exp, exp_ok := claim_i64(claims, "exp")
	iat, iat_ok := claim_i64(claims, "iat")
	auth_time, _ := claim_i64(claims, "auth_time")

	if iss != srv.cfg.oidc_issuer ||
		!claim_aud_contains(claims, srv.cfg.oidc_client_id) ||
		sub == "" ||
		nonce != txn.nonce ||
		!ev_ok ||
		!email_verified ||
		!exp_ok ||
		!iat_ok ||
		now >= exp + LOGOUT_TOKEN_SKEW_SECS ||
		iat > now + LOGOUT_TOKEN_SKEW_SECS {
		return failed_signin_redirect(srv)
	}
	if txn.max_age >= 0 && (auth_time <= 0 || now - auth_time > txn.max_age + LOGOUT_TOKEN_SKEW_SECS) {
		return failed_signin_redirect(srv)
	}

	ent_json := "{}"
	if ev, has_ent := claims["visi_entitlement"]; has_ent {
		if eb, merr := json.marshal(ev, allocator = context.temp_allocator); merr == nil {
			ent_json = string(eb)
		}
	}

	user, uerr := store_upsert_user(&srv.store, iss, sub, email, name, ent_json)
	if uerr != "" {
		return failed_signin_redirect(srv)
	}

	session_ttl: i64 = DEFAULT_SESSION_TTL_SECS
	if srv.cfg.visioffice_orgs {
		max_policy := sync_visioffice_orgs(srv, user)
		if max_policy > 0 && max_policy < session_ttl {
			session_ttl = max_policy
		}
	}

	// Native client handoff: mint one-time code and bounce to awen:// (no browser session cookie).
	if txn.is_native {
		raw_code, cerr := store_create_native_code(&srv.store, user.id, sid, txn.native_uri)
		if cerr != "" {
			return failed_signin_redirect(srv)
		}
		sep := "&" if strings.contains(txn.native_uri, "?") else "?"
		dest := fmt.tprintf("%s%scode=%s", txn.native_uri, sep, protocol.form_url_encode(raw_code))
		hdrs := make([][2]string, 3, context.temp_allocator)
		hdrs[0] = {"Location", dest}
		hdrs[1] = {"Cache-Control", "no-store"}
		hdrs[2] = {"Set-Cookie", build_set_cookie(srv.cfg, signin_cookie_name(srv.cfg), "", 0)}
		return Http_Response{status = 302, content_type = "text/plain; charset=utf-8", body = "Redirecting to Awen...", headers = hdrs}
	}

	_, raw_session, serr := store_create_session(&srv.store, user, sid, auth_time, session_ttl)
	if serr != "" {
		return failed_signin_redirect(srv)
	}

	hdrs := make([][2]string, 4, context.temp_allocator)
	hdrs[0] = {"Location", txn.return_path}
	hdrs[1] = {"Cache-Control", "no-store"}
	hdrs[2] = {"Set-Cookie", build_set_cookie(srv.cfg, signin_cookie_name(srv.cfg), "", 0)}
	hdrs[3] = {"Set-Cookie", build_set_cookie(srv.cfg, session_cookie_name(srv.cfg), raw_session, int(session_ttl))}
	return Http_Response{status = 302, content_type = "text/plain; charset=utf-8", body = "Signed in", headers = hdrs}
}

// GET /api/auth/session — suite-standard session endpoint.
handle_auth_session :: proc(srv: ^Server, req: Http_Request) -> Http_Response {
	hdrs := make([][2]string, 1, context.temp_allocator)
	hdrs[0] = {"Cache-Control", "no-store"}

	raw_cookie := get_cookie(req, session_cookie_name(srv.cfg))
	if sess, user, ok := store_get_session(&srv.store, raw_cookie); ok {
		User_View :: struct {
			id:    string `json:"id"`,
			name:  string `json:"name"`,
			email: string `json:"email"`,
		}
		Signed_In :: struct {
			signedIn:          bool                 `json:"signedIn"`,
			authMode:          string               `json:"authMode"`,
			visiofficeOrgs:    bool                 `json:"visiofficeOrgs"`,
			accountsConsoleUrl: string              `json:"accountsConsoleUrl,omitempty"`,
			accountsSettingsUrl: string             `json:"accountsSettingsUrl,omitempty"`,
			accountsAdminUrl:   string              `json:"accountsAdminUrl,omitempty"`,
			user:              User_View            `json:"user"`,
			expiresAt:         string               `json:"expiresAt"`,
			workspaces:        []protocol.Workspace `json:"workspaces"`,
		}
		ws_list := store_list_user_workspaces(&srv.store, user.id)
		resp := json_response(
			200,
			Signed_In{
				signedIn           = true,
				authMode           = srv.cfg.auth_mode,
				visiofficeOrgs     = srv.cfg.visioffice_orgs,
				accountsConsoleUrl = srv.cfg.oidc_issuer if srv.cfg.visioffice_orgs else "",
				accountsSettingsUrl = accounts_settings_url(srv.cfg) if srv.oidc.enabled else "",
				accountsAdminUrl   = accounts_admin_url(srv.cfg) if srv.oidc.enabled else "",
				user               = User_View{id = user.id, name = user.display_name, email = user.email},
				expiresAt          = format_iso8601_utc(sess.expires_at),
				workspaces         = ws_list,
			},
		)
		resp.headers = hdrs
		return resp
	}

	Signed_Out :: struct {
		signedIn:       bool   `json:"signedIn"`,
		authMode:       string `json:"authMode"`,
		visiofficeOrgs: bool   `json:"visiofficeOrgs"`,
		login:          string `json:"login"`,
		signup:         string `json:"signup"`,
	}
	resp := json_response(
		200,
		Signed_Out{
			signedIn       = false,
			authMode       = srv.cfg.auth_mode,
			visiofficeOrgs = srv.cfg.visioffice_orgs,
			login          = "/auth/login",
			signup         = accounts_signup_url(srv.cfg) if srv.oidc.enabled else "/auth/signup",
		},
	)
	resp.headers = hdrs
	return resp
}

// POST /auth/logout — ends Awen session, closes WS, returns/redirects to suite signout.
handle_auth_logout :: proc(srv: ^Server, req: Http_Request) -> Http_Response {
	// Native clients (desktop, iOS, Android) sign out with their device token: revoke it,
	// close its sockets, and return the Accounts sign-out URL for the app to open.
	// A browser cannot attach this bearer token cross-site, so no origin check is needed.
	if bearer := extract_bearer_token(req); strings.has_prefix(bearer, "awen_dev_") {
		if _, dt, ok := store_authenticate_device_token(&srv.store, bearer); ok {
			_ = store_revoke_device_token(&srv.store, dt.id)
			hub_disconnect_sessions(&srv.hub, {dt.id})
		}
		Native_Logout_Resp :: struct {
			ok:          bool   `json:"ok"`,
			signout_url: string `json:"signout_url"`,
		}
		resp := json_response(200, Native_Logout_Resp{ok = true, signout_url = suite_signout_url(srv) if srv.oidc.enabled else ""})
		hdrs := make([][2]string, 1, context.temp_allocator)
		hdrs[0] = {"Cache-Control", "no-store"}
		resp.headers = hdrs
		return resp
	}

	if !is_same_origin(srv, req) {
		return json_error(403, "cross-origin logout forbidden")
	}

	raw_cookie := get_cookie(req, session_cookie_name(srv.cfg))
	if sess, _, ok := store_get_session(&srv.store, raw_cookie); ok {
		_ = store_revoke_session(&srv.store, sess.id)
		hub_disconnect_sessions(&srv.hub, {sess.id})
	}

	signout_url := suite_signout_url(srv) if srv.oidc.enabled else "/"

	// If browser form submit expects HTML, 303 directly to suite sign-out; otherwise JSON for SPA.
	accept := req.headers["accept"]
	if strings.contains(accept, "text/html") && !strings.contains(accept, "application/json") {
		hdrs := make([][2]string, 3, context.temp_allocator)
		hdrs[0] = {"Location", signout_url}
		hdrs[1] = {"Cache-Control", "no-store"}
		hdrs[2] = {"Set-Cookie", build_set_cookie(srv.cfg, session_cookie_name(srv.cfg), "", 0)}
		return Http_Response{status = 303, content_type = "text/plain; charset=utf-8", body = "Signed out", headers = hdrs}
	}

	Logout_Resp :: struct {
		ok:          bool   `json:"ok"`,
		signout_url: string `json:"signout_url"`,
	}
	resp := json_response(200, Logout_Resp{ok = true, signout_url = signout_url})
	hdrs := make([][2]string, 2, context.temp_allocator)
	hdrs[0] = {"Cache-Control", "no-store"}
	hdrs[1] = {"Set-Cookie", build_set_cookie(srv.cfg, session_cookie_name(srv.cfg), "", 0)}
	resp.headers = hdrs
	return resp
}

@(private)
JTI_Claim_Result :: enum {
	New,
	Seen,
	Full,
}

@(private)
oidc_claim_jti :: proc(m: ^OIDC_Manager, jti: string, exp: i64, now: i64) -> JTI_Claim_Result {
	until := exp + LOGOUT_TOKEN_SKEW_SECS
	min_until := now + LOGOUT_TOKEN_MAX_AGE_SECS
	if until < min_until {
		until = min_until
	}

	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)

	for k, t in m.seen_jtis {
		if now >= t {
			delete_key(&m.seen_jtis, k)
		}
	}
	if jti in m.seen_jtis {
		return .Seen
	}
	if len(m.seen_jtis) >= MAX_SEEN_JTIS {
		return .Full
	}
	m.seen_jtis[strings.clone(jti)] = until
	return .New
}

@(private)
oidc_release_jti :: proc(m: ^OIDC_Manager, jti: string) {
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)
	delete_key(&m.seen_jtis, jti)
}

@(private)
parse_single_form_field :: proc(body: string, key: string) -> (val: string, ok: bool) {
	pairs := strings.split(body, "&", context.temp_allocator)
	count := 0
	for p in pairs {
		if p == "" {
			continue
		}
		eq := strings.index_byte(p, '=')
		if eq < 0 {
			continue
		}
		k := url_decode(p[:eq], context.temp_allocator)
		if k == key {
			count += 1
			val = url_decode(p[eq + 1:], context.temp_allocator)
		}
	}
	return val, count == 1 && val != ""
}

// POST /auth/backchannel-logout — OpenID Connect Back-Channel Logout 1.0 (ported from webauth/backchannel.go).
handle_backchannel_logout :: proc(srv: ^Server, req: Http_Request) -> Http_Response {
	no_store := make([][2]string, 1, context.temp_allocator)
	no_store[0] = {"Cache-Control", "no-store"}

	if !srv.oidc.enabled {
		r := json_error(501, "back-channel logout is not available")
		r.headers = no_store
		return r
	}
	if len(req.body) > MAX_LOGOUT_BODY_BYTES {
		r := json_error(400, "logout body too large")
		r.headers = no_store
		return r
	}

	raw_token, has_one := parse_single_form_field(req.body, "logout_token")
	if !has_one {
		r := json_error(400, "invalid logout token")
		r.headers = no_store
		return r
	}

	hdr, pay_bytes, sig_ok := oidc_verify_rs256(&srv.oidc, raw_token, context.temp_allocator)
	if !sig_ok {
		r := json_error(400, "invalid logout token")
		r.headers = no_store
		return r
	}

	typ_lower := strings.to_lower(hdr.typ, context.temp_allocator)
	if typ_lower != "logout+jwt" && typ_lower != "application/logout+jwt" {
		r := json_error(400, "invalid logout token")
		r.headers = no_store
		return r
	}

	val, perr := json.parse(pay_bytes, allocator = context.temp_allocator)
	if perr != .None {
		r := json_error(400, "invalid logout token")
		r.headers = no_store
		return r
	}
	claims, is_obj := val.(json.Object)
	if !is_obj {
		r := json_error(400, "invalid logout token")
		r.headers = no_store
		return r
	}

	now := protocol.now_unix()
	iss := claim_string(claims, "iss")
	jti := claim_string(claims, "jti")
	sub := claim_string(claims, "sub")
	sid := claim_string(claims, "sid")
	iat, iat_ok := claim_i64(claims, "iat")
	exp, exp_ok := claim_i64(claims, "exp")

	if iss != srv.cfg.oidc_issuer || !claim_aud_contains(claims, srv.cfg.oidc_client_id) {
		r := json_error(400, "invalid logout token")
		r.headers = no_store
		return r
	}
	if !iat_ok || iat > now + LOGOUT_TOKEN_SKEW_SECS || iat < now - LOGOUT_TOKEN_MAX_AGE_SECS {
		r := json_error(400, "invalid logout token")
		r.headers = no_store
		return r
	}
	if !exp_ok || now >= exp + LOGOUT_TOKEN_SKEW_SECS {
		r := json_error(400, "invalid logout token")
		r.headers = no_store
		return r
	}
	if jti == "" {
		r := json_error(400, "invalid logout token")
		r.headers = no_store
		return r
	}
	// Logout token MUST NOT contain nonce.
	if _, has_nonce := claims["nonce"]; has_nonce {
		r := json_error(400, "invalid logout token")
		r.headers = no_store
		return r
	}
	// events must contain back-channel logout JSON object.
	ev_valid := false
	if ev_val, has_ev := claims["events"]; has_ev {
		if ev_obj, ev_is_obj := ev_val.(json.Object); ev_is_obj {
			if bc_val, has_bc := ev_obj[BACKCHANNEL_LOGOUT_EVENT]; has_bc {
				if _, bc_is_obj := bc_val.(json.Object); bc_is_obj {
					ev_valid = true
				}
			}
		}
	}
	if !ev_valid || (sub == "" && sid == "") {
		r := json_error(400, "invalid logout token")
		r.headers = no_store
		return r
	}

	switch oidc_claim_jti(&srv.oidc, jti, exp, now) {
	case .Seen:
		r := json_error(400, "invalid logout token")
		r.headers = no_store
		return r
	case .Full:
		r := json_error(503, "busy")
		r.headers = no_store
		return r
	case .New:
	}

	ended_ids, end_err := store_end_sessions(&srv.store, iss, sub, sid)
	if end_err != "" {
		oidc_release_jti(&srv.oidc, jti)
		r := json_error(500, "could not end sessions")
		r.headers = no_store
		return r
	}

	hub_disconnect_sessions(&srv.hub, ended_ids)
	return Http_Response{status = 200, content_type = "text/plain; charset=utf-8", body = "", headers = no_store}
}

// POST /auth/native/exchange — exchanges one-time native handoff code for Awen device token.
handle_native_exchange :: proc(srv: ^Server, req: Http_Request) -> Http_Response {
	Body :: struct {
		code:     string `json:"code"`,
		platform: string `json:"platform"`,
		label:    string `json:"label"`,
	}
	b: Body
	if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil || b.code == "" {
		return json_error(400, "code is required")
	}
	raw_tok, dt, user, err := store_exchange_native_code(&srv.store, b.code, b.platform, b.label)
	if err != "" {
		return json_error(401, err)
	}
	Resp :: struct {
		device_token:    string               `json:"device_token"`,
		device_token_id: string               `json:"device_token_id"`,
		user:            protocol.User        `json:"user"`,
		workspaces:      []protocol.Workspace `json:"workspaces"`,
	}
	return json_response(
		200,
		Resp{
			device_token    = raw_tok,
			device_token_id = dt.id,
			user            = user,
			workspaces      = store_list_user_workspaces(&srv.store, user.id),
		},
	)
}

// --- Phase 2: VisiOffice Organisations (server-to-server) ---

@(private)
Visi_Org_Policy :: struct {
	require_passkey: bool `json:"require_passkey"`,
	session_max_age: i64  `json:"session_max_age"`,
}

@(private)
Visi_Org_Item :: struct {
	organisation_id:     string          `json:"organisation_id"`,
	id:                  string          `json:"id"`, // fallback tolerance
	name:                string          `json:"name"`,
	role:                string          `json:"role"`,
	storage_limit_bytes: i64             `json:"storage_limit_bytes"`,
	sign_in_policy:      Visi_Org_Policy `json:"sign_in_policy"`,
}

@(private)
Visi_Orgs_Response :: struct {
	organisations: []Visi_Org_Item `json:"organisations"`,
}

// Fetches all organisations for a user from accounts.visioffice.app and syncs local workspaces.
// Returns the smallest positive session_max_age across the user's orgs (0 if none).
sync_visioffice_orgs :: proc(srv: ^Server, user: protocol.User) -> (min_session_max_age: i64) {
	if !srv.cfg.visioffice_orgs || !srv.oidc.enabled {
		return 0
	}
	url := fmt.tprintf(
		"%s/api/apps/organisations?sub=%s",
		strings.trim_right(srv.cfg.oidc_issuer, "/"),
		protocol.form_url_encode(user.subject),
	)
	basic_hdr := httpclient.basic_auth_header(srv.cfg.oidc_client_id, srv.cfg.oidc_client_secret)
	resp := httpclient.get(url, {basic_hdr, "Accept: application/json"}, 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return 0
	}

	parsed: Visi_Orgs_Response
	if uerr := json.unmarshal(transmute([]byte)resp.body, &parsed, allocator = context.temp_allocator); uerr != nil {
		return 0
	}

	specs := make([]External_Org_Spec, len(parsed.organisations), context.temp_allocator)
	for item, i in parsed.organisations {
		oid := item.organisation_id if item.organisation_id != "" else item.id
		specs[i] = External_Org_Spec{
			organisation_id     = oid,
			name                = item.name,
			role                = item.role,
			storage_limit_bytes = item.storage_limit_bytes,
			session_max_age     = item.sign_in_policy.session_max_age,
		}
		if item.sign_in_policy.session_max_age > 0 {
			if min_session_max_age == 0 || item.sign_in_policy.session_max_age < min_session_max_age {
				min_session_max_age = item.sign_in_policy.session_max_age
			}
		}
	}

	events := make([dynamic]protocol.Event, context.temp_allocator)
	revoked_actors := store_sync_external_orgs(&srv.store, user, specs, events = &events)
	for evt in events {
		hub_broadcast_event(&srv.hub, evt)
	}
	if len(revoked_actors) > 0 {
		hub_disconnect_actors(&srv.hub, revoked_actors)
		agent_client_clear_actors(&srv.agent_clients, revoked_actors)
		write_token_cache_invalidate_actors(&srv.write_tokens, revoked_actors)
	}
	return min_session_max_age
}

// Re-checks membership in a VisiOffice organisation when last_verified_at exceeds org_recheck_secs.
ensure_org_membership_fresh :: proc(srv: ^Server, user: protocol.User, ws: protocol.Workspace, wm: Workspace_Member) -> bool {
	if !srv.cfg.visioffice_orgs || !srv.oidc.enabled || ws.external_org_id == "" {
		return true
	}
	now := protocol.now_unix()
	if now - wm.last_verified_at < srv.oidc.org_recheck_secs {
		return true
	}

	url := fmt.tprintf(
		"%s/api/apps/organisations?sub=%s&organisation_id=%s",
		strings.trim_right(srv.cfg.oidc_issuer, "/"),
		protocol.form_url_encode(user.subject),
		protocol.form_url_encode(ws.external_org_id),
	)
	basic_hdr := httpclient.basic_auth_header(srv.cfg.oidc_client_id, srv.cfg.oidc_client_secret)
	resp := httpclient.get(url, {basic_hdr, "Accept: application/json"}, 10, context.temp_allocator)
	if resp.status == 403 || resp.status == 404 {
		revoked := store_revoke_user_workspace_member(&srv.store, user.id, ws.id)
		hub_disconnect_actors(&srv.hub, revoked)
		agent_client_clear_actors(&srv.agent_clients, revoked)
		write_token_cache_invalidate_actors(&srv.write_tokens, revoked)
		return false
	}
	if resp.status == 200 {
		parsed: Visi_Orgs_Response
		if uerr := json.unmarshal(transmute([]byte)resp.body, &parsed, allocator = context.temp_allocator); uerr == nil {
			if len(parsed.organisations) == 0 {
				revoked := store_revoke_user_workspace_member(&srv.store, user.id, ws.id)
				hub_disconnect_actors(&srv.hub, revoked)
				agent_client_clear_actors(&srv.agent_clients, revoked)
				write_token_cache_invalidate_actors(&srv.write_tokens, revoked)
				return false
			}
			store_touch_workspace_verified(&srv.store, ws.id, user.id, parsed.organisations[0].role)
		}
	}
	return true
}

// Optional: report attachment storage usage per organisation and person to accounts.visioffice.app.
report_visioffice_org_storage :: proc(srv: ^Server, external_org_id: string, user_subject: string, used_bytes: i64) -> bool {
	if !srv.cfg.visioffice_orgs || !srv.oidc.enabled || external_org_id == "" || user_subject == "" {
		return false
	}
	Payload :: struct {
		organisation_id: string `json:"organisation_id"`,
		user_id:         string `json:"user_id"`,
		used_bytes:      i64    `json:"used_bytes"`,
		reported_at:     string `json:"reported_at"`,
	}
	body, merr := json.marshal(
		Payload{
			organisation_id = external_org_id,
			user_id         = user_subject,
			used_bytes      = used_bytes,
			reported_at     = format_iso8601_utc(protocol.now_unix()),
		},
		allocator = context.temp_allocator,
	)
	if merr != nil {
		return false
	}
	url := fmt.tprintf("%s/api/apps/organisation-storage", strings.trim_right(srv.cfg.oidc_issuer, "/"))
	basic_hdr := httpclient.basic_auth_header(srv.cfg.oidc_client_id, srv.cfg.oidc_client_secret)
	resp := httpclient.post(
		url,
		string(body),
		{basic_hdr, "Content-Type: application/json", "Accept: application/json"},
		10,
		context.temp_allocator,
	)
	return resp.err == "" && resp.status == 200
}

DEFAULT_STORAGE_REPORT_SECS :: 3600

// Reports attachment storage usage for every (organisation, person) pair to accounts.visioffice.app.
report_all_visioffice_org_storage :: proc(srv: ^Server) -> (sent: int, succeeded: int) {
	if !srv.cfg.visioffice_orgs || !srv.oidc.enabled {
		return 0, 0
	}
	entries := store_compute_org_storage_usage(&srv.store, context.temp_allocator)
	for entry in entries {
		sent += 1
		if report_visioffice_org_storage(srv, entry.external_org_id, entry.user_subject, entry.used_bytes) {
			succeeded += 1
		}
	}
	return sent, succeeded
}

@(private)
storage_report_loop :: proc(srv: ^Server) {
	interval := srv.cfg.storage_report_secs
	if interval <= 0 {
		interval = DEFAULT_STORAGE_REPORT_SECS
	}
	// Initial delay of 30s after boot, then every `interval` seconds (interruptible every 1s).
	wait_secs: i64 = 30
	if interval < wait_secs {
		wait_secs = interval
	}
	for sync.atomic_load(&srv.running) {
		for waited: i64 = 0; waited < wait_secs && sync.atomic_load(&srv.running); waited += 1 {
			time.sleep(1 * time.Second)
		}
		if !sync.atomic_load(&srv.running) {
			break
		}
		sent, ok_count := report_all_visioffice_org_storage(srv)
		if sent > 0 {
			fmt.printf("visioffice storage report: %d/%d org-user reports accepted\n", ok_count, sent)
		}
		free_all(context.temp_allocator)
		wait_secs = interval
	}
}
