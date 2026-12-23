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
- `/api/v1/discover`, `/api/v1/search`, `/api/v1/covers/*` — multi-domain catalog discovery & cover proxy
- `/api/v1/requests/*` — create, list, approve, decline, cancel
- `/api/v1/library/*` — unified ownership sync (`POST /api/v1/library/sync` is admin-only) & capability-gated fulfillment actions
- `/api/v1/watch-rules/*` — automated watch rule CRUD
- `/api/v1/users/me/dlsite/session`, `/api/v1/dlsite/purchases`, `/api/v1/users/me/api-keys` — per-user account endpoints
- `/api/v1/settings`, `/api/v1/instances/*`, `/api/v1/users/*` — admin configuration
- `/api/v1/webhooks/fulfillment/{instanceId}` — HMAC-verified inbound fulfillment webhooks
