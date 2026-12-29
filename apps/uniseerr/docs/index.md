# UniSeerr

!!! warning "Beta"
    UniSeerr v1.6.0 is currently in **beta**. API shapes and companion service integrations are actively evolving.

**UniSeerr** is a pure-API discovery and request portal unifying five media domains under a single self-hosted web interface:

- **Movies** — via **Radarr v3**
- **TV** — via **Sonarr v3** / **Whisparr v3**
- **Anime** — via **Sonarr v3** / **Scryer GraphQL**
- **Manga / Comics** — via **Inkarr** (Fulfillment Protocol v1)
- **Audio / Voiceworks** — via **Phonarr** (Fulfillment Protocol v1)

## Pure-API Boundary

UniSeerr mounts **`/config` only**. It contains zero `/data` mounts, zero download clients, zero archive extractors, and zero media transcoding binaries. All acquisition, extraction, tagging, and optional **KeigoSub** subtitle generation (companion service in development, releasing soon) happen inside your dedicated backend services.

## Quick Links

- [Installation](getting-started/installation.md) — deploy the ultra-lean `amd64`/`arm64` container.
- [Authentication & SSO](configuration/authentication.md) — local Argon2id, OIDC 1.0 PKCE, and trusted-proxy auth.
- [Integrations & Webhooks](configuration/integrations.md) — connect `*arr`, fulfillment services, and media servers.
- [Metadata Extensions](configuration/extensions.md) — install, verify, and configure Discover metadata extensions and repositories.
- [Adult Content Policy](configuration/adult-policy.md) — SFW-by-default global and per-user gating.
- [API Overview & Security](api/overview.md) — authentication headers, error envelope, and self-hosted Swagger UI.

## Metadata extension runtime

Self-hosted `*arr` and media-server integrations use direct Dart `ServiceHttpClient` clients. Removable JavaScript metadata extensions (including built-in `tmdb.js` and `anilist.js`, plus administrator-installed repository extensions approved via SHA-256 Trust Gate) run in a per-instance pool of four Dart worker isolates with QuickJS-ng. Calls use fresh contexts and yield while Dart handles DNS-pinned HTTPS requests and host-scoped credential injection. Idle runtimes expire after five minutes and are evicted immediately on update, disable, or removal. Source builds require a C compiler. UniSeerr contains zero Python runtime, zero store logins, and still delegates all acquisition to external services.
