# Installation

Phonarr publishes lean multi-arch container images for `linux/amd64` and `linux/arm64` based on `debian:trixie-slim` with zero WebKitGTK, Rust, or JVM dependencies.

## Docker Compose (Recommended)

Download [`compose.yaml`](https://raw.githubusercontent.com/AokazeNozomi/uniseerr/main/apps/phonarr/compose.yaml), generate a `RUNNER_TOKEN`, and start both containers:

```bash
curl -fsSLO https://raw.githubusercontent.com/AokazeNozomi/uniseerr/main/apps/phonarr/compose.yaml
export RUNNER_TOKEN="$(openssl rand -hex 32)"
docker compose up -d
```

Open `http://localhost:8090` to complete initial administrator account setup.

## Security Hardening Defaults

The default Compose stack runs both services with:

- `read_only: true` root filesystems and writable `/tmp` `tmpfs` mounts
- `cap_drop: [ALL]` and `no-new-privileges:true`
- `phonarr` running as `1000:10000` (configurable via `PUID` / `PGID`)
- `phonarr-runner` running as `65532:65532` with **zero** `/config` or `/data` mounts

## Environment Variables

See `.env.example` in the repository root for all supported variables, including reverse-proxy trust (`TRUSTED_PROXIES`), download clients, media servers, JP proxy settings, UniSeerr webhooks, and optional KeigoSub endpoints.
