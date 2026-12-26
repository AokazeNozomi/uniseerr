# UniSeerr

!!! warning "Beta"
    UniSeerr v1.0.0 is currently in **beta**. API shapes and companion service integrations are actively evolving.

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
- [Adult Content Policy](configuration/adult-policy.md) — SFW-by-default global and per-user gating.
- [API Overview & Security](api/overview.md) — authentication headers, error envelope, and self-hosted Swagger UI.

## Built-in provider runtime

Self-hosted `*arr` and media-server integrations use direct Dart `ServiceHttpClient` clients. Built-in JavaScript external catalog providers (`tmdb.js`, `anilist.js`) share four Dart worker isolates. Each active provider has its own QuickJS-ng runtime. Calls use fresh contexts and yield while the app handles HTTP and credentials. Requests to different hosts can overlap. Idle runtimes expire after five minutes. A native engine crash can affect the app. Source builds require a C compiler. The DLsite retail adapter runs in the bundled Python worker. UniSeerr receives no download scripts and still delegates acquisition to external services.
