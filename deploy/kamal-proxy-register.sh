#!/usr/bin/env bash
set -euo pipefail

# Register Awen and LiveKit with the host's kamal-proxy container.
# Run on the target host (e.g. visicomms-1) after starting docker-compose.prod.yml + docker-compose.kamal.yml.

AWEN_DOMAIN="${AWEN_DOMAIN:-chat.visioffice.app}"
AWEN_LIVEKIT_DOMAIN="${AWEN_LIVEKIT_DOMAIN:-rtc.chat.visioffice.app}"
KAMAL_PROXY_CONTAINER="${KAMAL_PROXY_CONTAINER:-kamal-proxy}"

echo "Registering ${AWEN_DOMAIN} -> awen-server:8080"
docker exec "${KAMAL_PROXY_CONTAINER}" kamal-proxy deploy awen-web \
  --target awen-server:8080 \
  --host "${AWEN_DOMAIN}" \
  --tls \
  --health-check-path /up \
  --forward-headers

echo "Registering ${AWEN_LIVEKIT_DOMAIN} -> awen-livekit:7880"
docker exec "${KAMAL_PROXY_CONTAINER}" kamal-proxy deploy awen-livekit \
  --target awen-livekit:7880 \
  --host "${AWEN_LIVEKIT_DOMAIN}" \
  --tls \
  --health-check-path / \
  --forward-headers

echo "Active kamal-proxy routes:"
docker exec "${KAMAL_PROXY_CONTAINER}" kamal-proxy list
