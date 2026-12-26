# syntax=docker/dockerfile:1.7

FROM node:22-bookworm-slim AS frontend-builder
ENV SCARF_ANALYTICS=false
WORKDIR /src/frontend
COPY frontend/package.json frontend/package-lock.json* ./
RUN if [ -f package-lock.json ]; then npm ci; else npm install; fi
COPY frontend/ ./
RUN npm run build

# Optional BuildKit override for local pre-push uniseerr_core builds.
# Regular builds retain the pinned dependency in pubspec.yaml.
FROM scratch AS provider-source
FROM dart:3.14-sdk AS dart-builder
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential clang \
      cmake \
      pkg-config \
      git \
      ca-certificates \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY pubspec.yaml pubspec.lock* analysis_options.yaml ./
COPY packages/phonarr_core/pubspec.yaml packages/phonarr_core/pubspec.yaml
COPY packages/phonarr_runner/pubspec.yaml packages/phonarr_runner/pubspec.yaml
RUN --mount=type=bind,from=provider-source,target=/provider-source \
    set -eu; \
    if [ -f /provider-source/pubspec.yaml ]; then \
      mkdir /foundation; \
      cp -R /provider-source/pubspec.yaml /provider-source/lib /provider-source/bin /foundation/; \
      printf 'dependency_overrides:\n  uniseerr_foundation:\n    path: /foundation\n' > pubspec_overrides.yaml; \
    fi; \
    dart pub get
COPY packages/ packages/
RUN dart run uniseerr_foundation:copy_providers /providers phonarr
RUN dart build cli --target=packages/phonarr_core/bin/phonarr.dart --output=/out

FROM python:3.13-slim-trixie AS provider-python
RUN python -m pip install --no-cache-dir --only-binary=:all: --target=/opt/provider-packages \
    dlsite-async==1.1.0 curl-cffi==0.17.1 beautifulsoup4==4.15.0 certifi==2026.11.20 \
    cffi==2.1.1 cryptography==51.0.1 lxml==6.2.1 pycparser==3.12 soupsieve==4.1.6 typing-extensions==4.16.0

FROM debian:trixie-slim AS runtime
RUN apt-get update && apt-get install -y --no-install-recommends \
      python3 ca-certificates \
      libsqlite3-0 \
      libargon2-1 \
      ffmpeg \
      flac \
      7zip \
      libarchive-tools \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 10000 phonarr \
    && useradd --uid 1000 --gid 10000 --home-dir /app --shell /usr/sbin/nologin phonarr \
    && mkdir -p /app /config /data \
    && chown -R 1000:10000 /app /config /data

WORKDIR /app
COPY --from=dart-builder /providers/ /app/providers/
COPY --from=provider-python /opt/provider-packages/ /usr/local/lib/python3.13/dist-packages/
ENV PROVIDER_DIRECTORY=/app/providers PROVIDER_PYTHON=/usr/bin/python3
RUN /usr/bin/python3 -I -B -c "from dlsite_async import DlsiteAPI, PlayAPI"
COPY --from=dart-builder --chown=1000:10000 /out/bundle/ /app/
COPY --from=frontend-builder --chown=1000:10000 /src/frontend/dist/ /app/static/
COPY --chown=1000:10000 docs/api/openapi.yaml /app/docs/api/openapi.yaml

ENV STATIC_DIR=/app/static \
    PORT=8090 \
    CONFIG_DIR=/config \
    DATA_DIR=/data

USER 1000:10000
EXPOSE 8090

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD bash -c 'exec 3<>/dev/tcp/127.0.0.1/${PORT:-8090} && printf "GET /healthz HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n" >&3 && head -n 1 <&3 | grep -q "200"'

ENTRYPOINT ["/app/bin/phonarr"]
