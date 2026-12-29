# API Overview & Interactive Reference

Inkarr exposes a typed Fulfillment Protocol v1 and management HTTP API documented by `docs/api/openapi.yaml` and served directly from your running instance.

## Self-Hosted Swagger UI

Once signed in, open **`/api-docs`** on your Inkarr server (for example `http://localhost:8092/api-docs`).

The Swagger UI bundle is compiled into the container image by Vite with:

- Zero external CDN requests (only `swagger-ui.css` and `swagger-ui-bundle.js` copied to `/app/static/swagger-ui/`)
- Zero inline JavaScript (compatible with `script-src 'self'`)
- `validatorUrl: null`
- `persistAuthorization: false`
- OpenAPI 3.1 schema served at `/api-docs/openapi.yaml`

## Authentication & Request Contract

All API endpoints (except `/healthz` and `/api/v1/auth/{status,setup,login}`) require an authenticated browser session cookie or a trusted external proxy header (`AUTH_MODE=external` with `TRUSTED_PROXIES`).

`X-Api-Key` callers are strictly scoped to the Fulfillment Protocol v1 boundary:

- Allowed: `GET /api/v1/system/status` and `/api/v1/requests*` (`POST /api/v1/requests`, `GET /api/v1/requests`, `GET /api/v1/requests/status`, `DELETE /api/v1/requests/{id}`, `POST /api/v1/requests/{id}/cancel`).
- Denied (`403`): catalog, releases, library, extensions, settings, system summary, `/api-docs`, and `releaseOverride` inside `POST /api/v1/requests`.

Mutating JSON endpoints (`POST`, `PUT`, `PATCH`) enforce `Content-Type: application/json` (sending `{}` for empty-body actions) and return structured errors in the form:

```json
{
  "error": {
    "code": "digest_mismatch",
    "message": "Expected SHA-256 digest does not match bundle."
  }
}
```

## Core Endpoint Groups

- **Auth (`/api/v1/auth/status`, `/api/v1/auth/setup`, `/api/v1/auth/login`, `/api/v1/auth/logout`)**: session checks, initial setup (10-character minimum password), sign in, and sign out.
- **System (`/api/v1/system/status`, `/api/v1/system/summary`)**: Fulfillment capability discovery and redacted configuration status.
- **Library (`/api/v1/library`)**: list manga/comics/doujinshi works with page/chapter counts and canonical IDs, rescan nested library directories (`POST /api/v1/library/scan`), toggle ongoing chapter monitoring (`PATCH /api/v1/library/{externalId}/monitoring`), run an immediate single-work or due-work chapter check (`POST /api/v1/library/{externalId}/check-updates`, `POST /api/v1/library/check-updates`), refresh metadata (`POST /api/v1/library/{externalId}/actions/hydrate`), and re-inject `ComicInfo.xml` (`POST /api/v1/library/{externalId}/actions/reinject_comicinfo`).
- **Catalog (`/api/v1/catalog/browse`, `/api/v1/catalog/search`, `/api/v1/catalog/{providerId}/{externalId}`, `/api/v1/catalog/cover/{ref}`)**: browse and search enabled extensions (and built-in AniList metadata search) from the **Browse** tab or via Fulfillment Protocol v1 (returning `items`, `hasMore`, and optional `nextCursor` and redacted `warnings`), with opaque raster-only cover proxying.
- **Queue & Requests (`/api/v1/queue`, `/api/v1/requests`, `/api/v1/releases/search`)**: monitor pipeline jobs, submit requests (including `translate: true` with `options.translateOnly: true` for existing/library works), cancel active requests (`DELETE /api/v1/requests/{id}`), and run interactive Prowlarr searches.
- **Extensions (`/api/v1/extensions`, `/api/v1/extensions/repos`, `/api/v1/extensions/{extensionId}/settings`)**: manage multi-ecosystem repositories (`aidoku`, `paperback`, `mangayomi`, `tachi`; optional `name` with automatic initial sync), sync, delete, install, approve with `expectedSha256`, disable bundles through `UnisourceTrustGate`, and update per-extension settings (secret-like keys are redacted as `[REDACTED]` on read and preserved when omitted or echoed as `[REDACTED]`).
- **Settings (`/api/v1/settings`)**: read and update non-secret runtime preferences (`autoHydrateAniList`, `autoMonitorManga` (default `false`), `chapterMonitorIntervalDays`).
