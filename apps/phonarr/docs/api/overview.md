# API Overview & Interactive Reference

Phonarr exposes a typed Fulfillment Protocol v1 and management HTTP API documented by `docs/api/openapi.yaml` and served directly from your running instance.

## Self-Hosted Swagger UI

Once signed in, open **`/api-docs`** on your Phonarr server (for example `http://localhost:8090/api-docs`).

The Swagger UI bundle is compiled into the container image by Vite with:

- Zero external CDN requests
- Zero inline JavaScript (compatible with `script-src 'self'`)
- `validatorUrl: null`
- `persistAuthorization: false`
- OpenAPI 3.1 schema served at `/api-docs/openapi.yaml`

## Authentication

All API endpoints (except `/healthz` and `/api/v1/auth/{status,setup,login}`) require either an authenticated browser session cookie, a trusted external proxy header (`AUTH_MODE=external` with `TRUSTED_PROXIES`), or a valid `X-Api-Key` header:

- `GET /api/v1/auth/status` — check initialization and session state
- `POST /api/v1/auth/setup` — create the initial administrator account
- `POST /api/v1/auth/login` — sign in
- `POST /api/v1/auth/logout` — clear the session

## Core Endpoint Groups

- **System (`/api/v1/system/status`, `/api/v1/system/summary`)**: Fulfillment capability discovery and redacted configuration status.
- **Catalog (`/api/v1/catalog/browse`, `/api/v1/catalog/search`, `/api/v1/catalog/{providerId}/{externalId}`, `/api/v1/catalog/cover/{ref}`)**: browse/search approved `.px` extensions and DLsite, with opaque raster-only cover proxying.
- **Library (`/api/v1/library`)**: list works, trigger KeigoSub generation (`generate_subtitles`), toggle EN/bilingual LRC mode (`set_lrc_mode`), browse extras, download `.cbz` archives (`/extras/export.cbz`), and save `.cbz` exports to `DOUJINSHI_DIR` (`export_extras_cbz`).
- **Queue & Requests (`/api/v1/queue`, `/api/v1/requests`, `/api/v1/releases/search`)**: monitor jobs, cancel requests, and run interactive Prowlarr release searches.
- **Extensions (`/api/v1/extensions`, `/api/v1/extensions/repos`)**: manage external repositories, install `.px` bundles, and approve or disable bundles through `UnisourceTrustGate`.
- **Settings (`/api/v1/settings`)**: read and update non-secret runtime preferences.

## Provider sessions

Use `/api/v1/users/{userId}/providers/{providerId}/session` for GET, PUT and DELETE.
GET returns status without cookie values. Legacy providers accept a cookie string
or an array. For verified receivers, echo the GET response's `sessionProtocol`
and short-lived `revision` in PUT with the scoped `cookies` array. The app
checks purchase access before saving. A stale revision returns HTTP 409.
When GET advertises `downloadProtocol` as `originals-v1`, a separate
interactive grant can send that value as `sessionProtocol` with both scoped
cookie sets. `downloads` indicates whether both scopes are stored. A new
`verified-v1` sync replaces this grant with read-only access. The receiver
checks ownership again for each original archive and rejects playback files.
DELETE revokes pending writes and clears saved access.
GET `/api/v1/users/{userId}/providers/{providerId}/purchases` lists purchases
for the requested user and provider.
