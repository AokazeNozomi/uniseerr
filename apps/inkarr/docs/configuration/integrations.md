# Integrations & Komga

Inkarr separates secrets (configured strictly via environment variables) from non-secret status (`GET /api/v1/system/summary`) and persisted runtime preferences (`GET /api/v1/settings`, `PUT /api/v1/settings`). Secret values are never echoed back in API responses or logs.

## Indexers & Download Clients

| Service | Environment Variables | Purpose |
| --- | --- | --- |
| **Prowlarr** | `PROWLARR_URL`, `PROWLARR_API_KEY` | Interactive manga, comics, and doujinshi release search (`GET /api/v1/releases/search`) and grabbing |
| **SABnzbd** | `SABNZBD_URL`, `SABNZBD_API_KEY` | Usenet download fulfillment |
| **qBittorrent** | `QBITTORRENT_URL`, `QBITTORRENT_USERNAME`, `QBITTORRENT_PASSWORD` | BitTorrent download fulfillment |
| **Remote Path Mappings** | `REMOTE_PATH_MAPPINGS_JSON` | Maps download-client paths safely into `DATA_DIR` |

## Media Servers, Metadata & Companion Services

| Service | Environment Variables | Purpose |
| --- | --- | --- |
| **Komga** | `KOMGA_URL`, `KOMGA_API_KEY`, `KOMGA_LIBRARY_ID` | Triggers library refreshes after atomic `.cbz` import into `MANGA_DIR` or `DOUJINSHI_DIR` |
| **KeigoSub (Optional)** | `KEIGOSUB_URL`, `KEIGOSUB_API_KEY` | Opt-in translation job submission (`POST /api/v1/jobs` with `source: "inkarr"`) when a request sets `translate: true` (including `options.translateOnly: true` for existing/library works) |
| **AniList** | `ANILIST_ENABLED` | Scoped AniList metadata refresh (`POST /api/v1/library/{externalId}/actions/hydrate`) |
| **UniSeerr Webhook** | `WEBHOOK_URL`, `WEBHOOK_SECRET`, `WEBHOOK_INSTANCE_ID` | Optional HMAC-SHA256 signed Fulfillment Protocol v1 push updates |
| **Library Directories** | `MANGA_DIR`, `DOUJINSHI_DIR` | Read-only environment-configured destination paths |

## Authentication Modes

- **`AUTH_MODE=local` (default):** Initial setup enforces a minimum 10-character password, Argon2id hashing, HttpOnly SameSite cookies, and same-origin CSRF checks.
- **`AUTH_MODE=external`:** Delegates authentication to your reverse proxy (for example Authelia). Set `TRUSTED_PROXIES` to the proxy IP/CIDR allowlist so `Remote-User` headers are only accepted from trusted hops. When unauthenticated, the web UI displays an External Authentication Required screen with a Retry button and zero password inputs.

## Persisted Runtime Preferences

Configure non-secret pipeline defaults in **Settings** (`PUT /api/v1/settings`):

- **`autoHydrateAniList`** (default `true`): Automatically fetch AniList metadata for newly imported manga works.
- **`autoMonitorManga`** (default `false`): Automatically enable ongoing chapter monitoring for newly imported multi-chapter manga works when `chapterMonitorIntervalDays` is greater than `0`.
- **`chapterMonitorIntervalDays`** (default `7`; allowed values: `0`, `3`, `7`, `14`, `30`; `0` disables scheduled per-work checks): Cadence for rate-safe ongoing chapter monitoring.

## Rate-Safe Ongoing Chapter Monitoring

Inkarr supports opt-in (`monitored = true`) ongoing manga chapter checks with a configurable scheduler tick (`CHAPTER_MONITOR_TICK_MINUTES`, default `60`, set `0` to disable). To avoid overloading upstream sources:

- Checks are strictly sequential per extension (`concurrency = 1`) with polite spacing (`5s` default delay between works) and a bounded drip cap (`10` works per run).
- Backoff scales progressively (`base -> 2x -> 4x`, capped at `30` days), and completed/cancelled works are automatically unmonitored.
- New chapters are deduplicated against both `downloaded_chapters_json`, on-disk `.cbz` chapter numbers, and active requests.
- Per-extension circuit breakers cool down for 1 hour after HTTP `429` (respecting `Retry-After`) or 3 consecutive upstream errors.

## Library Scanning

`POST /api/v1/library/scan` recursively groups nested `.cbz` directories under `MANGA_DIR` (for example `manga/<source>/<series>/`) by their parent series directory, disambiguates duplicate `local` folder basenames with a deterministic SHA-256 path suffix, and atomically prunes stale container rows strictly superseded by nested works beneath them.

## JP Egress Proxy

Set `JP_PROXY_URL` on `inkarr-runner` to route outbound runner requests for geo-restricted hosts (including host-pinned `/rpc/v1/media/fetch` requests enforced with DNS-pinned `PublicHttpClient` and pre-DNS rejection of internal/reserved/single-label domains).

!!! warning "Proxy Egress Hardening (DNS Rebinding / SSRF)"
    `JP_PROXY_URL` must itself be egress-only and ACL-restricted against RFC1918 private networks (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`), link-local (`169.254.0.0/16`), and loopback addresses (`127.0.0.0/8`, `::1`). Blocking private and loopback destinations at the proxy layer prevents DNS rebinding against internal services.
