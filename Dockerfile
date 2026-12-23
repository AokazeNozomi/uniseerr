# syntax=docker/dockerfile:1

FROM node:22-bookworm-slim AS frontend-builder
WORKDIR /src/frontend
ENV SCARF_ANALYTICS=false
COPY frontend/package.json frontend/package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY frontend/ ./
RUN npm run build

FROM dart:3.14-sdk AS dart-builder
WORKDIR /src
COPY pubspec.yaml pubspec.lock ./
RUN dart pub get
COPY bin/ ./bin/
COPY lib/ ./lib/
RUN dart build cli --target=bin/uniseerr.dart --output=/out

FROM debian:trixie-slim AS runtime
RUN apt-get update \
  && apt-get install -y --no-install-recommends ca-certificates libsqlite3-0 libargon2-1 \
  && rm -rf /var/lib/apt/lists/* \
  && groupadd --gid 10000 uniseerr \
  && useradd --uid 1000 --gid 10000 --home-dir /config --no-create-home --shell /usr/sbin/nologin uniseerr \
  && mkdir -p /app /config \
  && chown -R 1000:10000 /app /config

WORKDIR /app
COPY --from=dart-builder --chown=1000:10000 /out/bundle/ /app/
COPY --from=frontend-builder --chown=1000:10000 /src/frontend/dist/ /app/static/
COPY --chown=1000:10000 docs/api/openapi.yaml /app/docs/api/openapi.yaml

ENV PORT=8080 \
    HOST=0.0.0.0 \
    CONFIG_DIR=/config \
    STATIC_DIR=/app/static \
    OPENAPI_PATH=/app/docs/api/openapi.yaml

VOLUME ["/config"]
EXPOSE 8080

USER 1000:10000

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD ["/bin/bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/${PORT:-8080} && printf 'GET /healthz HTTP/1.0\\r\\nHost: 127.0.0.1\\r\\n\\r\\n' >&3 && head -n 1 <&3 | grep -q '200'"]

ENTRYPOINT ["/app/bin/uniseerr"]
