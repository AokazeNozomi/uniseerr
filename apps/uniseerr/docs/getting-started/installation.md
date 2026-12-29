# Installation

UniSeerr ships as a multi-arch (`linux/amd64` and `linux/arm64`) `debian:trixie-slim` container containing only the compiled Dart binary, static React bundle, OpenAPI spec, `ca-certificates`, `libsqlite3-0`, `libargon2-1`, and the removable `tmdb.js` / `anilist.js` metadata extensions (zero Python, download, archive-extraction, or transcoding binaries).

## Docker Compose (Recommended)

Download the zero-`.env` ready `compose.yaml` and start the container:

```bash
curl -fsSLO https://raw.githubusercontent.com/AokazeNozomi/uniseerr/main/apps/uniseerr/compose.yaml
docker compose up -d
```

Open `http://localhost:8080` to create the initial administrator account (minimum 10-character password).

## Container Hardening Defaults

The published `compose.yaml` runs with:

- Non-root UID/GID `1000:10000`
- `read_only: true` root filesystem with `/tmp` on `tmpfs`
- `cap_drop: [ALL]` and `security_opt: [no-new-privileges:true]`
- Single persistent volume: `/config` (zero `/data` mount required)

## Environment Variables

| Variable | Default | Description |
| --- | --- | --- |
| `PORT` | `8080` | HTTP listen port inside the container |
| `BIND_HOST` | `0.0.0.0` | Bind address (legacy alias: `HOST`) |
| `CONFIG_DIR` | `/config` | Directory storing SQLite database and `0600`-isolated credential files |
| `LOG_LEVEL` | `info` | Logging verbosity (`debug`, `info`, `warn`, `error`) |
| `AUTH_MODE` | `local` | Authentication mode: `local`, `oidc`, or `external` |
| `PUBLIC_BASE_URL` | unset | External origin for OIDC callbacks and deep links (legacy alias: `PUBLIC_URL`) |
| `TRUSTED_PROXIES` | unset | Comma-separated proxy IP/CIDR allowlist for forwarded headers and `external` auth |
| `ALLOW_ADULT_CONTENT` | `false` | Default global adult-content setting before being overridden in **Settings** |
| `TMDB_API_KEY` | unset | Optional TMDB v3 API key |
| `ANILIST_ENABLED` | `true` | Enable built-in AniList GraphQL metadata discovery |
| `OIDC_ISSUER_URL` | unset | OIDC issuer URL (required when `AUTH_MODE=oidc`) |
| `OIDC_CLIENT_ID` | unset | OIDC client ID |
| `OIDC_CLIENT_SECRET` | unset | OIDC client secret |
| `OIDC_PROVIDER_NAME` | `OIDC` | Display name for the OIDC identity provider |
| `OIDC_SCOPES` | `openid profile email` | Space-separated OIDC scopes |
| `OIDC_ALLOWED_GROUPS` | unset | Comma-separated groups permitted to sign in via OIDC |
| `OIDC_ADMIN_GROUPS` | unset | Comma-separated OIDC groups granted the `admin` role |
| `OIDC_ADULT_GROUPS` | unset | Comma-separated OIDC groups granted `allowAdult` |
| `OIDC_AUTO_LOGIN` | `false` | Automatically redirect unauthenticated users to OIDC login when `OIDC_ALLOW_LOCAL_FALLBACK` is `false` |
| `OIDC_ALLOW_LOCAL_FALLBACK` | `false` | Show local username/password sign-in alongside OIDC |
| `EXTERNAL_ADMIN_USERS` | unset | Comma-separated `Remote-User` values granted the `admin` role in `external` mode |
| `EXTERNAL_ADMIN_GROUPS` | unset | Comma-separated `Remote-Groups` values granted the `admin` role in `external` mode |
| `LIBRARY_SYNC_INTERVAL_MINUTES` | `15` | Periodic Media Server availability sync interval in minutes (`0` disables) |
| `REQUEST_POLL_INTERVAL_SECONDS` | `60` | Periodic Fulfillment/availability request polling interval in seconds (`0` disables) |
| `JP_PROXY_URL` | unset | Optional egress proxy for metadata extensions declaring `jpProxyPolicy` (`preferred` or `always`) |

UniSeerr stores its SQLite database and encrypted/redacted integration settings under `/config` (protect `/config` with host-level disk encryption or backups as appropriate). When `JP_PROXY_URL` is configured, ensure it is egress-only and ACL-restricted against private, loopback, and link-local IP ranges.

## Health Check

UniSeerr exposes an unauthenticated liveness probe at `GET /healthz`. The container image checks this endpoint via bash `/dev/tcp` so no `curl` or `wget` binary is required in the runtime image.
