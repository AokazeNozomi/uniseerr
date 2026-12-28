# syntax=docker/dockerfile:1.7

FROM node:22-bookworm-slim AS frontend-builder
ENV SCARF_ANALYTICS=false
WORKDIR /src
COPY package.json package-lock.json ./
COPY packages/arr-ui/package.json packages/arr-ui/package.json
COPY apps/uniseerr/frontend/package.json apps/uniseerr/frontend/package.json
COPY apps/inkarr/frontend/package.json apps/inkarr/frontend/package.json
COPY apps/phonarr/frontend/package.json apps/phonarr/frontend/package.json
RUN npm ci --no-audit --no-fund
COPY packages/arr-ui/ packages/arr-ui/
COPY apps/inkarr/frontend/ apps/inkarr/frontend/
RUN npm run build --workspace=apps/inkarr/frontend

FROM dart:3.14-sdk AS dart-builder
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential clang \
      cmake \
      pkg-config \
      git \
      ca-certificates \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY pubspec.yaml pubspec.lock analysis_options.yaml ./
COPY packages/uniseerr_core/pubspec.yaml packages/uniseerr_core/pubspec.yaml
COPY packages/uniseerr_providers/pubspec.yaml packages/uniseerr_providers/pubspec.yaml
COPY apps/uniseerr/pubspec.yaml apps/uniseerr/pubspec.yaml
COPY apps/inkarr/server/pubspec.yaml apps/inkarr/server/pubspec.yaml
COPY apps/inkarr/runner/pubspec.yaml apps/inkarr/runner/pubspec.yaml
COPY apps/phonarr/server/pubspec.yaml apps/phonarr/server/pubspec.yaml
COPY apps/phonarr/runner/pubspec.yaml apps/phonarr/runner/pubspec.yaml
COPY tests/integration/pubspec.yaml tests/integration/pubspec.yaml
RUN dart pub get
COPY packages/uniseerr_core/lib/ packages/uniseerr_core/lib/
COPY packages/uniseerr_providers/bin/ packages/uniseerr_providers/bin/
COPY packages/uniseerr_providers/lib/ packages/uniseerr_providers/lib/
COPY apps/inkarr/server/bin/ apps/inkarr/server/bin/
COPY apps/inkarr/server/lib/ apps/inkarr/server/lib/
RUN dart run uniseerr_providers:copy_providers /providers inkarr
RUN dart build cli --target=apps/inkarr/server/bin/inkarr.dart --output=/out

FROM debian:trixie-slim AS runtime
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates \
      libsqlite3-0 \
      libargon2-1 \
      7zip \
      libarchive-tools \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 10000 inkarr \
    && useradd --uid 1000 --gid 10000 --home-dir /app --shell /usr/sbin/nologin inkarr \
    && mkdir -p /app /config /data \
    && chown -R 1000:10000 /app /config /data

WORKDIR /app
COPY --from=dart-builder --chown=1000:10000 /providers/ /app/providers/
ENV PROVIDER_DIRECTORY=/app/providers
COPY --from=dart-builder --chown=1000:10000 /out/bundle/ /app/
COPY --from=frontend-builder --chown=1000:10000 /src/apps/inkarr/frontend/dist/ /app/static/
COPY --chown=1000:10000 apps/inkarr/docs/api/openapi.yaml /app/docs/api/openapi.yaml

ENV STATIC_DIR=/app/static \
    PORT=8092 \
    CONFIG_DIR=/config \
    DATA_DIR=/data

USER 1000:10000
EXPOSE 8092

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD bash -c 'exec 3<>/dev/tcp/127.0.0.1/${PORT:-8092} && printf "GET /healthz HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n" >&3 && head -n 1 <&3 | grep -q "200"'

ENTRYPOINT ["/app/bin/inkarr"]
