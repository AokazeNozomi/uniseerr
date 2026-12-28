# Authentication & SSO

UniSeerr supports three authentication modes configured via `AUTH_MODE`.

## `local` (Default)

- Uses Argon2id password hashing via `Argon2FfiHasher`.
- On first startup, the UI guides you through creating the initial administrator account with a **10-character minimum password**.
- Sessions use `HttpOnly`, `SameSite` cookies and require same-origin protection on mutating routes.

## `oidc`

- Implements OpenID Connect 1.0 Authorization Code flow with **PKCE (`S256`)**, browser-binding cookie verification, JWKS signature verification, and user keying by `(issuer, sub)`.
- Required variables: `OIDC_ISSUER_URL`, `OIDC_CLIENT_ID`, and `PUBLIC_BASE_URL` (plus `OIDC_CLIENT_SECRET` for confidential clients).
- Optional OIDC settings:
  - `OIDC_PROVIDER_NAME` (default: `OIDC`): Display name for the identity provider shown on the SSO button (`Sign in with <OIDC_PROVIDER_NAME>`, falling back to `Sign in with SSO` when empty).
  - `OIDC_SCOPES` (default: `openid profile email`): Space-separated scopes requested during sign-in.
  - `OIDC_ALLOWED_GROUPS`: Comma-separated groups permitted to access UniSeerr (matched case-insensitively).
  - `OIDC_ADMIN_GROUPS`: Comma-separated groups mapped to the `admin` role (matched case-insensitively).
  - `OIDC_ADULT_GROUPS`: Comma-separated groups granted per-user `allowAdult` access (matched case-insensitively; still gated by global `allowAdultContent`).
  - `OIDC_AUTO_LOGIN` (default: `false`): Automatically redirect unauthenticated users to `/api/v1/auth/oidc/login` when `OIDC_ALLOW_LOCAL_FALLBACK` is `false` and no authentication error is displayed.
  - `OIDC_ALLOW_LOCAL_FALLBACK` (default: `false`): Enable local initial setup and local username/password sign-in alongside the SSO button. When `false`, local setup (`POST /api/v1/auth/setup`) is disabled and the initial administrator signs in via OIDC.

## `external` (Reverse-Proxy SSO)

- Designed for reverse proxies such as Authelia or Authentik.
- **Fail-closed:** `TRUSTED_PROXIES` must list the exact proxy IP/CIDR allowlist. Requests without a verified `Remote-User` header from a trusted proxy receive an **External Authentication Required** screen with a **Retry** button and zero password inputs.
- Optional role mapping variables:
  - `EXTERNAL_ADMIN_USERS`: Comma-separated `Remote-User` usernames granted the `admin` role.
  - `EXTERNAL_ADMIN_GROUPS`: Comma-separated `Remote-Groups` names granted the `admin` role (parsed strictly on commas so spaces inside group names such as `Home Admins` are preserved; matched case-insensitively).
- Local **Sign out** controls are automatically hidden in `external` mode so identity remains managed by your reverse proxy.

## Personal API Keys

Users can create personal API keys under **Account → Personal API Keys**. Keys are shown once upon creation and accepted via the `X-Api-Key` header using constant-time comparison. Listing, creating, and revoking personal API keys requires an interactive browser session cookie; API keys cannot be used to manage API keys.
