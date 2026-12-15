# Stage 1: Build Vite + React web client (platform-independent static assets)
FROM --platform=$BUILDPLATFORM node:22-bookworm-slim AS web-builder
RUN corepack enable && corepack prepare pnpm@10 --activate
WORKDIR /src/apps/web
COPY apps/web/package.json apps/web/pnpm-lock.yaml ./
RUN pnpm install --frozen-lockfile
COPY apps/web/ ./
RUN pnpm build

# Stage 2: Build Odin awen-server and awen CLI with pinned compiler
FROM debian:bookworm-slim AS odin-builder
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl tar python3 clang lld libpq-dev libcurl4-openssl-dev zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY awen.lock ./
COPY scripts/ ./scripts/
RUN bash scripts/setup-odin.sh
COPY packages/ ./packages/
COPY schema/ ./schema/
COPY server/ ./server/
COPY cli/ ./cli/
RUN mkdir -p build \
    && ./scripts/odin.sh build server -collection:awen=packages -o:speed -out:build/awen-server \
    && ./scripts/odin.sh build cli    -collection:awen=packages -o:speed -out:build/awen

# Stage 3: Minimal non-root runtime image
FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl libpq5 libcurl4 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 --home-dir /srv/awen awen
WORKDIR /srv/awen
COPY --from=odin-builder /src/build/awen-server /usr/local/bin/awen-server
COPY --from=odin-builder /src/build/awen /usr/local/bin/awen
COPY --from=web-builder /src/apps/web/dist /srv/awen/web

ENV AWEN_HOST=0.0.0.0
ENV AWEN_PORT=8080
ENV AWEN_STATIC_DIR=/srv/awen/web

USER awen
EXPOSE 8080
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
    CMD curl -fsS http://127.0.0.1:8080/v1/health || exit 1
ENTRYPOINT ["/usr/local/bin/awen-server"]
