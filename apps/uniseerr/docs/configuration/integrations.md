# Integrations & Webhooks

All external services are configured under **Settings → Service Instances**. Stored API keys and webhook secrets are **write-only** — they are never echoed back in API responses or form inputs.

## Supported Service Types

| Type | Domain / Purpose | Notes |
| --- | --- | --- |
| `radarr` | Movies | Radarr v3 API |
| `sonarr` | TV & Anime | Sonarr v3 API |
| `whisparr` | TV & Video | Whisparr v3 API |
| `scryer` | Anime | Scryer GraphQL API |
| `inkarr` | Manga / Comics | Fulfillment Protocol v1 |
| `phonarr` | Audio / Voiceworks | Fulfillment Protocol v1 (optional **KeigoSub** integration releasing soon) |
| `jellyfin` | Media Server | Deep links and library sync |
| `komga` | Media Server | Deep links and library sync |
| `shoko` | Media Server | Deep links and library sync |

## Scryer API key

Scryer needs an API key for requests. If the instance shows **API key missing**, select **Add API key**, enter the key in the write-only field, and select **Save Changes**.

**Test Connection** checks only `GET /health`. It can pass without a key. **API Key Set** confirms that a key is stored. Neither check verifies access to the GraphQL API.

## Origin-Change Secret Protection

When editing an existing instance, changing the URL **origin** (scheme, host, or port) triggers a warning and requires re-entering the API key and webhook secret so stored credentials cannot accidentally be sent to a different host.

## Metadata Extensions & Content Sources

UniSeerr mirrors Seerr: Discover, Search, and detail pages are powered exclusively by approved metadata extensions (bundled removable `tmdb.js` and `anilist.js`, plus administrator-installed repository extensions). UniSeerr contains zero store logins, zero site scrapers, and zero Python runtime. Availability sync (`POST /api/v1/library/sync`) queries only Media Servers (**Jellyfin**, **Komga**, and **Shoko**). Content sources, release pickers, library browsing, and post-processing live directly inside **Inkarr** and **Phonarr**, and UniSeerr calls only their `GET /api/v1/system/status` and `/api/v1/requests*` endpoints via `X-Api-Key`.

## Opt-In KeigoSub Translation

Each request accepts an optional `translate` boolean (default `false`):

- On **Radarr**, **Sonarr**, **Whisparr**, and **Scryer**, `translate: true` resolves or creates and attaches the `"keigosub"` tag.
- On **Inkarr** and **Phonarr**, `translate: true` is forwarded in the Fulfillment v1 request payload so the receiving service submits a non-fatal KeigoSub job after promotion when configured.

For already-requested or already-available titles, use post-request translation:

- `POST /api/v1/requests/{id}/translate` — flags a pending/unassigned request or dispatches a `translateOnly` job for an active/available request (allowed for admins, `autoApprove` users, or the original requester).
- `POST /api/v1/requests/translate` — creates a translation-only request for an available title with no prior request (dispatched immediately for admins/`autoApprove` users; pending with quota enforcement for regular users).

## Advanced Request Routing, Overrides, Blocklist & Issues

- **4K, profiles, tags, seasons & partial availability:** `GET /api/v1/requests/options` exposes matching acquisition instances (including `has4k` and admin-only defaults), and `GET /api/v1/instances/{id}/options` fetches live root folders, quality profiles, tags, and Scryer libraries. Requests support `is4k`, `seasons`, `monitorType` (`all`, `future`, `missing_and_future`, `specific_seasons`), and admin-only overrides (`targetInstanceId`, `rootFolderPath`, `qualityProfileId`, `libraryId`, `tags`). Pending or unassigned approved requests can be edited (`PATCH /api/v1/requests/{id}`) and dispatched (`POST /api/v1/requests/{id}/dispatch`); terminal requests can be deleted (`DELETE /api/v1/requests/{id}`) while preserving quota history.
- **Override Rules (`/api/v1/override-rules`):** Priority-ordered rules match `mediaTypes`, `providerIds`, `genres`, `languages`, `userIds`, `isAdult`, and `is4k` to apply routing overrides while skipping adult-targeting rules when `effectiveAllowAdult` is `false`.
- **Blocklist (`/api/v1/blocklist`):** Admin-curated title blocklist preventing new requests, filtered and monotonically ratcheted under `AdultPolicy`.
- **Issues (`/api/v1/issues`):** Users can report `video`, `audio`, `subtitles`, or `other` issues (with optional `problemSeason`/`problemEpisode`) and reply in comment threads; admins can resolve/reopen (`POST /api/v1/issues/{id}/status`) or delete issues with adult-isolated notifications.

## Regional Egress Proxy (`JP_PROXY_URL`)

Set optional `JP_PROXY_URL` on UniSeerr to route outbound traffic for metadata extensions declaring `jpProxyPolicy` (`preferred` or `always`), overridable per extension via `useProxy` (`true`/`false`/`null`).

!!! warning "Proxy Egress Hardening (DNS Rebinding / SSRF)"
    `JP_PROXY_URL` must be egress-only and ACL-restricted against RFC1918 private networks (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`), link-local (`169.254.0.0/16`), and loopback addresses (`127.0.0.0/8`, `::1`).

## Fulfillment v1 Inbound Webhooks

Configured Inkarr and Phonarr instances push progress and completion events to:

```text
POST /api/v1/webhooks/fulfillment/{instanceId}
```

Webhooks are verified with HMAC-SHA256 (`HmacWebhookSigner`), a 300-second replay window, and strict instance binding (`fulfillment_instance_id == instanceId`).

## Outbound Notification Webhooks

Configure separate **SFW** and **Adult (18+)** webhook URLs under **Settings → General & Webhooks** so adult request notifications never leak into general channels.
