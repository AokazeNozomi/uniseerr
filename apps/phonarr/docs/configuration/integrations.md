# Integrations & KeigoSub

Phonarr separates secrets (configured strictly via environment variables) from non-secret status (`GET /api/v1/system/summary`) and preferences (`GET /api/v1/settings`, `PUT /api/v1/settings`). Secret values are never echoed back in API responses or logs.

## Indexers & Download Clients

| Service | Environment Variables | Purpose |
| --- | --- | --- |
| **Prowlarr** | `PROWLARR_URL`, `PROWLARR_API_KEY` | Interactive audio release search (`GET /api/v1/releases/search`, categories `3000`, `3030`, `3040`) and grabbing |
| **SABnzbd** | `SABNZBD_URL`, `SABNZBD_API_KEY` | Usenet download fulfillment |
| **qBittorrent** | `QBITTORRENT_URL`, `QBITTORRENT_USERNAME`, `QBITTORRENT_PASSWORD` | BitTorrent download fulfillment |
| **Remote Path Mappings** | `REMOTE_PATH_MAPPINGS_JSON` | Maps download-client paths safely into `DATA_DIR` |

## Media Servers & Companion Services

| Service | Environment Variables | Purpose |
| --- | --- | --- |
| **Jellyfin** | `JELLYFIN_URL`, `JELLYFIN_API_KEY`, `JELLYFIN_ASMR_LIBRARY_ID` | Debounced library refresh after atomic ASMR import |
| **UniSeerr Webhook** | `WEBHOOK_URL`, `WEBHOOK_SECRET`, `WEBHOOK_INSTANCE_ID` | Optional HMAC-SHA256 signed Fulfillment Protocol v1 push updates |
| **Doujinshi Library Export** | `DOUJINSHI_DIR` | Export bundled artwork/booklet extras as `.cbz` archives |

## KeigoSub (Optional)

!!! note "In Development / Releasing Soon"
    **KeigoSub** is an optional companion AI subtitle service currently in development by the author and releasing soon. You do not need KeigoSub to use Phonarr.

When configured with `KEIGOSUB_URL` and `KEIGOSUB_API_KEY`:

- Each library work displays its live KeigoSub status badge (`none`, `queued`, `processing`, `ready`, `error`, or `unavailable`).
- Completed ASMR imports submit a non-fatal `POST /api/v1/jobs` request to KeigoSub (with `source: "phonarr"`) strictly when the request sets `translate: true`.
- Requests with `translate: true` and `options.translateOnly: true` submit a translation-only KeigoSub job for an existing/library work (or attach to an active job) without re-downloading.
- **Generate Subs** triggers `POST /api/v1/library/{externalId}/actions/generate_subtitles`.
- **Toggle EN / Bilingual LRC** switches active sidecar lyrics mode (`en-only` or `bilingual`) via `POST /api/v1/library/{externalId}/actions/set_lrc_mode`.

## JP Egress Proxy

Set `JP_PROXY_URL` on `phonarr-runner` only to route geo-restricted requests for extensions whose manifest declares `jpProxyPolicy: "fallback_403_451"` or `"always"`.

!!! warning "Proxy Egress Hardening (DNS Rebinding / SSRF)"
    `JP_PROXY_URL` must itself be egress-only and ACL-restricted against RFC1918 private networks (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`), link-local (`169.254.0.0/16`), and loopback addresses (`127.0.0.0/8`, `::1`). Because DNS resolution for proxied requests occurs on the proxy host, blocking private and loopback destinations at the proxy layer is required to prevent DNS rebinding against internal services.
