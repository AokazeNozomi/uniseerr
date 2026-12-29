# API Overview & Security

UniSeerr exposes a versioned REST API under `/api/v1/` and bundles an **authenticated, zero-CDN Swagger UI** directly inside every release image.

## Interactive Documentation

Sign in as an authenticated user and open:

- `/api-docs` — self-hosted Swagger UI (`swagger-ui.css` and `swagger-ui-bundle.js` served from `/swagger-ui/`)
- `/api-docs/openapi.yaml` — OpenAPI specification matching runtime routes

## Authentication

Supply one of the following:

- Session cookie issued by `/api/v1/auth/login`, `/api/v1/auth/setup`, or `/api/v1/auth/oidc/login`
- Personal API key header: `X-Api-Key: <key>` (accepted on API endpoints except `/api/v1/users/me/api-keys*`, which require an interactive session cookie)
- Trusted-proxy header when `AUTH_MODE=external`: `Remote-User: <username>`

## Error Envelope

All error responses return a structured JSON envelope:

```json
{
  "error": {
    "code": "adult_policy_denied",
    "message": "Adult content is disabled for this account."
  }
}
```

## Mutating Requests & CSRF Protection

All `POST`, `PUT`, and `PATCH` requests should send `Content-Type: application/json` (with `{}` when no payload fields are required). Cookie-authenticated mutations are protected by same-origin validation.

## Core Route Groups

- `/healthz` — unauthenticated liveness check
- `/api/v1/auth/*` — status, setup, login, logout, OIDC PKCE flow
- `/api/v1/discover`, `/api/v1/discover/providers`, `/api/v1/catalog/browse`, `/api/v1/search`, `/api/v1/covers/*` — extension-driven multi-domain catalog discovery (with `railOffset`/`railLimit`, `failedProviders`, `providerCounts`), searchable provider listing, and dynamic cover proxy
- `/api/v1/extensions`, `/api/v1/extensions/repos/*`, `/api/v1/extensions/install`, `/api/v1/extensions/{id}/approve`, `/api/v1/extensions/{id}/auth/{login,logout}`, `/api/v1/extensions/{id}/settings`, `/api/v1/extensions/restore-builtins` — admin-only metadata extension repository sync (optional `name` with auto-sync), SHA-256 Trust Gate approval, optional `useProxy` override, account sign-in/logout & cookie fallback, redacted secret settings, removal (with built-in tombstones), and restore
- `/api/v1/requests/*` — options lookup, create (with optional `sourceUrl`, `translate`, `is4k`, profiles/tags/seasons/monitorType), paginated list (`?status=&limit=&offset=`, default `limit=100`, max `200`, returning `{ items, total, limit, offset, hasMore }`, including `status=active`), edit (`PATCH`), delete terminal (`DELETE`), approve (optional `targetInstanceId`), dispatch (`POST /{id}/dispatch`), post-request translation (`POST /translate`, `POST /{id}/translate`), decline, cancel
- `/api/v1/override-rules/*` — admin-only priority-ordered request routing override rules
- `/api/v1/blocklist/*` — paginated title blocklist (`?q=&limit=&offset=`, default `limit=100`, max `200`) preventing requests (with SQL `AdultPolicy` filtering)
- `/api/v1/issues/*` — paginated media issue reports (`?status=&issueType=&limit=&offset=`, default `limit=100`, max `200`), comment threads, and admin resolution/deletion
- `/api/v1/library/*` — read-only Media Server availability sync (`POST /api/v1/library/sync` is admin-only; queries Jellyfin, Komga, and Shoko only), escaped search (`?q=`), and allowlisted sorting (`?sort=recent|title_asc|title_desc`)
- `/api/v1/users/me/api-keys` — personal API key management (create, list, revoke)
- `/api/v1/settings`, `/api/v1/instances/*` (including live `GET /api/v1/instances/{id}/options`), `/api/v1/users/*` — admin configuration
- `/api/v1/webhooks/fulfillment/{instanceId}` — HMAC-verified inbound fulfillment webhooks
