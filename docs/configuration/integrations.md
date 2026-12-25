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

## Per-user provider sessions

Each user can import a cookie for a selected store under **Account → Personal provider session**. UniSeerr stores it under `/config/provider_sessions/` with POSIX `0600` file isolation (never echoed or logged) and syncs it automatically to every configured **Inkarr** and **Phonarr** instance, enabling purchased library browsing without re-entering cookies in multiple apps.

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

## Bundled DLsite integration (`dlsite-async` + `curl-cffi`)

Open **Account → Personal provider session** over HTTPS or localhost and
select DLsite. The Python extension uses the unmodified `dlsite-async` PyPI
package for public lookups, password sign-in and purchased works. Public
lookups carry no personal session. The client handles TLS and the app supplies
validated public addresses. Only login can follow redirects between the
approved HTTPS hosts. Redirects that could replay a password are rejected.

The pinned client expects a Japanese confirmation message after sign-in.
If an approved redirect finishes without that message, the extension uses
the same client to open DLsite Play and request authorization. These two
GET requests use the current session and never resubmit the password.

UniSeerr verifies purchased-library access on a fresh client before replacing
a session. It stores separate Play and storefront cookie scopes in a per-user
file under `/config/provider_local_sessions/` with mode `0600`. A failed login
leaves the previous session intact.

Choose **Sync purchase access** to share the scoped session with eligible
Inkarr and Phonarr instances listed on the account page. Each needs an API
key and HTTPS or loopback. UniSeerr checks compatibility before sending a
session and preserves existing download permissions on instances already
authorized for downloads. Each receiving app verifies purchase access before
saving it. Check each result and retry failed syncs after fixing the
instance. Disconnect clears local access and requests remote removal. Use
**Retry disconnect** if a destination was unavailable. Passwords stay out of
sync requests. Manual cookie imports are disabled for DLsite.

Choose **Allow downloads** on a specific compatible instance to share
storefront access for purchased originals. Choose **Switch to read-only** to
revoke storefront access on that instance while keeping purchase lookup.
Only receivers stream original archives with `curl-cffi`. Viewer-only and
encrypted works are unsupported.

The pinned client cannot submit a verification code or complete a browser
challenge. A failed password sign-in can also mean that additional verification
is required. Do not disable account security to use this feature.
