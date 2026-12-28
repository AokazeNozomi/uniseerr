# syntax=docker/dockerfile:1.7

FROM node:22-bookworm-slim AS frontend-builder
WORKDIR /src
ENV SCARF_ANALYTICS=false
COPY package.json package-lock.json ./
COPY packages/arr-ui/package.json packages/arr-ui/package.json
COPY apps/uniseerr/frontend/package.json apps/uniseerr/frontend/package.json
COPY apps/inkarr/frontend/package.json apps/inkarr/frontend/package.json
COPY apps/phonarr/frontend/package.json apps/phonarr/frontend/package.json
RUN npm ci --no-audit --no-fund
COPY packages/arr-ui/ packages/arr-ui/
COPY apps/uniseerr/frontend/ apps/uniseerr/frontend/
RUN npm run build --workspace=apps/uniseerr/frontend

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
COPY apps/uniseerr/bin/ apps/uniseerr/bin/
COPY apps/uniseerr/lib/ apps/uniseerr/lib/
RUN dart run uniseerr_providers:copy_providers /providers uniseerr
RUN dart build cli --target=apps/uniseerr/bin/uniseerr.dart --output=/out

FROM debian:trixie-slim AS runtime
RUN apt-get update \
  && apt-get install -y --no-install-recommends ca-certificates libsqlite3-0 libargon2-1 \
  && rm -rf /var/lib/apt/lists/* \
  && groupadd --gid 10000 uniseerr \
  && useradd --uid 1000 --gid 10000 --home-dir /config --no-create-home --shell /usr/sbin/nologin uniseerr \
  && mkdir -p /app /config \
  && chown -R 1000:10000 /app /config

WORKDIR /app
COPY --from=dart-builder --chown=1000:10000 /providers/ /app/providers/
ENV PROVIDER_DIRECTORY=/app/providers
COPY --from=dart-builder --chown=1000:10000 /out/bundle/ /app/
COPY --from=frontend-builder --chown=1000:10000 /src/apps/uniseerr/frontend/dist/ /app/static/
COPY --chown=1000:10000 apps/uniseerr/docs/api/openapi.yaml /app/docs/api/openapi.yaml

ENV PORT=8080 \
    BIND_HOST=0.0.0.0 \
    CONFIG_DIR=/config \
    STATIC_DIR=/app/static \
    OPENAPI_PATH=/app/docs/api/openapi.yaml

VOLUME ["/config"]
EXPOSE 8080

USER 1000:10000

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD ["/bin/bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/${PORT:-8080} && printf 'GET /healthz HTTP/1.0\\r\\nHost: 127.0.0.1\\r\\n\\r\\n' >&3 && head -n 1 <&3 | grep -q '200'"]

ENTRYPOINT ["/app/bin/uniseerr"]
