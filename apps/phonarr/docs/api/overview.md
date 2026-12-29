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

All API endpoints (except `/healthz` and `/api/v1/auth/{status,setup,login}`) require an authenticated browser session cookie or a trusted external proxy header (`AUTH_MODE=external` with `TRUSTED_PROXIES`):

- `GET /api/v1/auth/status` — check initialization and session state
- `POST /api/v1/auth/setup` — create the initial administrator account
- `POST /api/v1/auth/login` — sign in
- `POST /api/v1/auth/logout` — clear the session

`X-Api-Key` callers are strictly scoped to the Fulfillment Protocol v1 boundary:

- Allowed: `GET /api/v1/system/status` and `/api/v1/requests*` (`POST /api/v1/requests`, `GET /api/v1/requests`, `GET /api/v1/requests/status`, `DELETE /api/v1/requests/{id}`, `POST /api/v1/requests/{id}/cancel`).
- Denied (`403`): catalog, releases, library, extensions, settings, system summary, `/api-docs`, and `releaseOverride` inside `POST /api/v1/requests`.

## Core Endpoint Groups

- **System (`/api/v1/system/status`, `/api/v1/system/summary`)**: Fulfillment capability discovery and redacted configuration status.
- **Catalog (`/api/v1/catalog/browse`, `/api/v1/catalog/search`, `/api/v1/catalog/{providerId}/{externalId}`, `/api/v1/catalog/cover/{ref}`)**: browse and search approved `.px` extensions from the **Browse** tab or via Fulfillment Protocol v1 (returning `items`, `hasMore`, and optional `nextCursor` and redacted `warnings`), with opaque raster-only cover proxying.
- **Library (`/api/v1/library`)**: list works (with `coverUrl`), serve symlink-safe magic-byte-verified `folder.jpg` covers (`GET /api/v1/library/{externalId}/cover?providerId={providerId}` with `nosniff`, sandbox CSP, and `private, no-store`), rescan works (`POST /api/v1/library/scan`), trigger KeigoSub generation (`generate_subtitles`), toggle EN/bilingual LRC mode (`set_lrc_mode`), browse extras, download `.cbz` archives (`/extras/export.cbz`), and save `.cbz` exports to `DOUJINSHI_DIR` (`export_extras_cbz`).
- **Queue & Requests (`/api/v1/queue`, `/api/v1/requests`, `/api/v1/releases/search`)**: monitor jobs, submit requests (including `translate: true` with `options.translateOnly: true` for existing/library works), cancel requests, and run interactive Prowlarr release searches.
- **Extensions (`/api/v1/extensions`, `/api/v1/extensions/repos`, `/api/v1/extensions/{extensionId}/settings`)**: manage external repositories (optional `name` with automatic initial sync), install `.px` bundles, approve or disable bundles through `TrustGate`, and update per-extension settings (secret-like keys are redacted as `[REDACTED]` on read and preserved when omitted or echoed as `[REDACTED]`).
- **Settings (`/api/v1/settings`)**: read and update non-secret runtime preferences.
