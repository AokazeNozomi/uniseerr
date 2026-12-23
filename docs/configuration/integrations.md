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

Scryer needs an API key for library sync and requests. If the instance shows **API key missing**, select **Add API key**, enter the key in the write-only field, and select **Save Changes**.

**Test Connection** checks only `GET /health`. It can pass without a key. **API Key Set** confirms that a key is stored. Neither check verifies access to the GraphQL API.

## Origin-Change Secret Protection

When editing an existing instance, changing the URL **origin** (scheme, host, or port) triggers a warning and requires re-entering the API key and webhook secret so stored credentials cannot accidentally be sent to a different host.

## Per-User DLsite Session Sync

Each user can import their personal DLsite cookie once under **Account → Personal DLsite Session**. UniSeerr stores it under `/config/dlsite_cookies/` with POSIX `0600` file isolation (never echoed or logged) and syncs it automatically to every configured **Inkarr** and **Phonarr** instance, enabling purchased library browsing without re-entering cookies in multiple apps.

## Regional Egress Proxies

UniSeerr communicates only with metadata APIs and your internal service instances over HTTP/HTTPS. Optional regional egress proxies for geo-restricted upstream traffic are configured on external runner sidecars such as `phonarr-runner` or `inkarr-runner`, not on UniSeerr.

## Fulfillment v1 Inbound Webhooks

Configured Inkarr and Phonarr instances push progress and completion events to:

```text
POST /api/v1/webhooks/fulfillment/{instanceId}
```

Webhooks are verified with HMAC-SHA256 (`HmacWebhookSigner`), a 300-second replay window, and strict instance binding (`fulfillment_instance_id == instanceId`).

## Outbound Notification Webhooks

Configure separate **SFW** and **Adult (18+)** webhook URLs under **Settings → General & Webhooks** so adult request notifications never leak into general channels.
