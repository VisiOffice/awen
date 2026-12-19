# Deploying Awen (`chat.visioffice.app`)

Production deployment uses `deploy/docker-compose.prod.yml` with:
- `awen` (Odin server + compiled Vite/React SPA, listening on `127.0.0.1:${AWEN_BIND_PORT:-8080}`, pulled from the multi-arch GHCR image `ghcr.io/visioffice/awen:latest` for `linux/amd64` and `linux/arm64` — or built from source with `--build`)
- `postgres` (PostgreSQL 17 with embedded migrations applied on startup)
- `livekit` (LiveKit SFU for Syncs, signaling on `127.0.0.1:${AWEN_LIVEKIT_BIND_PORT:-7880}`, WebRTC on TCP `7881` + UDP `50000-50050`)
- Cloudflare R2 for presigned attachment uploads (`AWEN_S3_REGION=auto`)
- Optional `caddy` service (`--profile caddy`) for standalone boxes without an existing reverse proxy

## Production today: hil-1

Since 2026-12-17, production runs on **hil-1**, a Proxmox host, and no longer on `visicomms-1`. Don't deploy Awen
to `visicomms-1` any more.

- Awen runs in a VM with Docker Compose: `docker-compose.prod.yml` plus
  [`docker-compose.hil1.yml`](docker-compose.hil1.yml), with no kamal overlay.
- A Caddy container on the host's private network terminates TLS and proxies `chat.visioffice.app` to the VM's
  port `8080`, and `rtc.chat.visioffice.app` to its port `7880`. The host forwards LiveKit's TCP `7881` and UDP
  `50000-50050` to the VM.
- DNS: both names are DNS-only `A` records, with no `AAAA`.

```bash
cd /srv/awen/deploy
C="docker compose -f docker-compose.prod.yml -f docker-compose.hil1.yml --env-file .env.prod"
$C pull awen && $C up -d --wait
curl -fsS https://chat.visioffice.app/v1/health
```

Host access and the runbook are kept privately, not in this repo. When files in `deploy/` change, copy them to
the VM's `/srv/awen/deploy`. Leave `.env.prod` and `docker-compose.hil1.yml` as they are.

### Hosted Agent Runtime & Live Sync Transcription Workers

`deploy/docker-compose.prod.yml` includes two optional worker services behind Docker Compose profiles:
- **`agent-runtime`** (`profiles: ["agents"]`): runs hosted AI agents (`@mentions`, DMs, proactive suggestions, VisiWrite Team Memory, and Nightly Summaries). Requires `AWEN_RUNTIME_SECRET` and `ANTHROPIC_API_KEY` (plus `AWEN_ACCOUNTS_BASE_URL` and `AWEN_WRITE_URL`).
- **`stt-bridge`** (`profiles: ["stt"]`): joins active LiveKit Syncs over the private Docker network (`ws://livekit:7880`) and streams live transcripts into Awen. Requires `AWEN_RUNTIME_SECRET` and `DEEPGRAM_API_KEY`.

Enable one or both by adding `COMPOSE_PROFILES=agents,stt` (and the API keys) to `/srv/awen/deploy/.env.prod`, then run:

```bash
cd /srv/awen/deploy
C="docker compose -f docker-compose.prod.yml -f docker-compose.hil1.yml --env-file .env.prod"
$C up -d --build --wait
```

The sections below cover setting up a new host.

## 1. DNS & Firewall

- **`chat.visioffice.app`** → `A` / `AAAA` pointing to the host IP (can be Cloudflare-proxied or DNS-only).
- **`rtc.chat.visioffice.app`** → `A` / `AAAA` pointing to the host IP with **Cloudflare proxy OFF (DNS-only / grey cloud)** so WebRTC UDP media reaches LiveKit directly.
- Open firewall inbound rules on the host:
  - `TCP 80`, `TCP 443` (HTTP/HTTPS + WebSockets)
  - `TCP 7881` (LiveKit WebRTC-over-TCP fallback)
  - `UDP 50000-50050` (LiveKit WebRTC media)

## 2. Cloudflare R2 Bucket CORS

Create an R2 bucket (e.g. `awen-media`) and an R2 API token with Object Read & Write on that bucket. Configure the bucket CORS policy so browsers on `chat.visioffice.app` can PUT and GET presigned URLs directly:

```json
[
  {
    "AllowedOrigins": ["https://chat.visioffice.app"],
    "AllowedMethods": ["GET", "PUT", "HEAD"],
    "AllowedHeaders": ["*"],
    "ExposeHeaders": ["ETag"],
    "MaxAgeSeconds": 3600
  }
]
```

## 3. Host Reverse Proxy (Existing Box)

### Option A: `kamal-proxy` (e.g. `visicomms-1`, production until 2026-12-17)

If the host runs `kamal-proxy` on the external `kamal` Docker network, layer `deploy/docker-compose.kamal.yml` and register the two routes with `deploy/kamal-proxy-register.sh`:

```bash
# Using the prebuilt GHCR image (no Odin compilation on the host):
docker compose -f deploy/docker-compose.prod.yml -f deploy/docker-compose.kamal.yml --env-file deploy/.env.prod pull awen
docker compose -f deploy/docker-compose.prod.yml -f deploy/docker-compose.kamal.yml --env-file deploy/.env.prod up -d
bash deploy/kamal-proxy-register.sh

# Or build locally from source instead:
docker compose -f deploy/docker-compose.prod.yml -f deploy/docker-compose.kamal.yml --env-file deploy/.env.prod up -d --build
```

Note: `kamal-proxy` provisions Let's Encrypt TLS via HTTP-01, so both `chat.visioffice.app` and `rtc.chat.visioffice.app` should point to the host IP with Cloudflare proxy OFF (DNS-only / grey cloud) — at least during certificate issuance, and always for `rtc.chat.visioffice.app` so WebRTC UDP reaches LiveKit directly.

### Option B: Caddy (Existing or Standalone)

If the host already runs Caddy on ports 80/443, add these two site blocks (matching `AWEN_BIND_PORT` / `AWEN_LIVEKIT_BIND_PORT`):

```caddyfile
chat.visioffice.app {
	encode zstd gzip
	header {
		Strict-Transport-Security "max-age=63072000; includeSubDomains; preload"
		X-Content-Type-Options "nosniff"
		X-Frame-Options "DENY"
		Referrer-Policy "no-referrer"
	}
	reverse_proxy 127.0.0.1:8080 {
		flush_interval -1
	}
}

rtc.chat.visioffice.app {
	reverse_proxy 127.0.0.1:7880 {
		flush_interval -1
	}
}
```

(If you are on a fresh box with no existing proxy, skip this and start Compose with `--profile caddy`.)

### Option C: Web client on Cloudflare Workers

Cloudflare can serve the web client, as with the other VisiOffice web apps. The Worker in
[`apps/web/worker/index.ts`](../apps/web/worker/index.ts) serves the built page on `chat.visioffice.app`. It passes
`/v1/*` (including the `/v1/ws` WebSocket), `/auth/*`, `/api/*` and `/up` through to the server at a separate
origin name (`API_ORIGIN`, `chat-api.visioffice.app`). Browsers and the native apps keep using
`chat.visioffice.app` as their one origin, so cookies, the OIDC callback and back-channel logout don't change.
`AWEN_PUBLIC_URL` stays `https://chat.visioffice.app`.

Each request passed on carries a shared secret in `X-Awen-Origin-Secret`, and the visitor's IP in
`X-Awen-Client-IP`. The proxy in front of the server must refuse requests without the secret, and must turn the IP
header into `X-Forwarded-For`, which the server's rate limits read. With Caddy, keep the secret in Caddy's
environment, not in the Caddyfile:

```caddyfile
chat-api.visioffice.app {
	@worker header X-Awen-Origin-Secret {$AWEN_ORIGIN_SECRET}
	handle @worker {
		reverse_proxy 127.0.0.1:8080 {
			header_up -X-Awen-Origin-Secret
			header_up X-Forwarded-For {http.request.header.X-Awen-Client-IP}
			flush_interval -1
		}
	}
	respond 403
}
```

`rtc.chat.visioffice.app` keeps pointing straight at the server, DNS-only. WebRTC media can't go through Cloudflare.

```bash
cd apps/web
pnpm dlx wrangler@4.172.1 secret put AWEN_ORIGIN_SECRET   # once, the same value as the proxy's
pnpm deploy                                             # build, then wrangler deploy
pnpm test:worker                                        # the Worker's routing and header tests
```

Switching an existing host over:
1. Add the `chat-api` DNS record and the proxy site, and set the secret on both sides.
2. Deploy the Worker. Its custom domain takes over `chat.visioffice.app` from the old `A` record.
3. Remove the server's own `chat.visioffice.app` site from the proxy.

The server image still contains the page, so a host without the Worker keeps working.

## 4. Secrets & Launch

Copy `deploy/.env.prod.example` to `deploy/.env.prod` (`chmod 600 deploy/.env.prod`) and populate secrets from VisiPass (`vp`) — `op://Awen/GRID_CLIENT/credential` for `AWEN_OIDC_CLIENT_SECRET`, plus Postgres, LiveKit, and R2 credentials stored in the `Awen` vault. Or inject `op://` references directly at start time via `vp run` / `vp inject`.

### Prebuilt GHCR Image (Recommended)

Every tagged release publishes multi-architecture (`linux/amd64`, `linux/arm64`) images to GitHub Container Registry (`ghcr.io/visioffice/awen:latest` and `ghcr.io/visioffice/awen:<tag>`). Pulling the prebuilt image deploys in seconds without compiling Odin or Node on your VPS. To pin a specific release, set `AWEN_IMAGE=ghcr.io/visioffice/awen:v0.3.0` in `deploy/.env.prod`.

```bash
# Shared box (existing host reverse proxy):
docker compose -f deploy/docker-compose.prod.yml --env-file deploy/.env.prod pull awen
docker compose -f deploy/docker-compose.prod.yml --env-file deploy/.env.prod up -d

# Or render deploy/.env.prod from VisiPass without exposing secrets:
vp inject -i deploy/.env.prod.template -o deploy/.env.prod

# Standalone box (bundled Caddy):
docker compose -f deploy/docker-compose.prod.yml --env-file deploy/.env.prod pull awen
docker compose -f deploy/docker-compose.prod.yml --env-file deploy/.env.prod --profile caddy up -d
```

### Building from Source

If you want to run an unreleased commit or local patches, pass `--build` to compile `Dockerfile` locally:

```bash
# Shared box:
docker compose -f deploy/docker-compose.prod.yml --env-file deploy/.env.prod up -d --build

# Standalone box (bundled Caddy):
docker compose -f deploy/docker-compose.prod.yml --env-file deploy/.env.prod --profile caddy up -d --build
```

## 5. Post-Deploy Verification

1. `curl -fsS https://chat.visioffice.app/v1/health` (and `/up`) → `{"ok":true,"service":"awen",...,"auth_mode":"oidc"}`.
2. `curl -fsS https://chat.visioffice.app/api/auth/session` → `{"authenticated":false,"auth_mode":"oidc",...}`.
3. Open `https://chat.visioffice.app` in a browser → click Sign in → verify redirect through `accounts.visioffice.app`, callback to `/auth/callback`, organisation sync via `GET /api/apps/organisations`, WebSocket connection, file upload to R2, and a LiveKit Sync.
4. Sign out from `accounts.visioffice.app` (or another suite app) → verify `POST /auth/backchannel-logout` revokes the Awen session and closes the WebSocket.

## 6. Automated Backups & Restore

The `backup` sidecar (`deploy/backup/`) runs a compressed `pg_dump` every 24h (`AWEN_BACKUP_INTERVAL_SECS`), uploads `backups/postgres/awen-YYYYMMDD-HHMMSSZ.sql.gz` to R2 (`awen-media`), and prunes backups older than `AWEN_BACKUP_KEEP_DAYS` (default 30, always keeping at least 3).

```bash
# Trigger an immediate one-shot backup:
docker compose -f deploy/docker-compose.prod.yml -f deploy/docker-compose.kamal.yml --env-file deploy/.env.prod run --rm backup --once

# Restore a downloaded dump into the Postgres container:
gunzip -c awen-20261214-230000Z.sql.gz | docker compose -f deploy/docker-compose.prod.yml exec -T postgres psql -U awen -d awen
```
