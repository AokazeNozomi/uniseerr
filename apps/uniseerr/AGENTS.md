# AGENTS.md — UniSeerr Engineering & Documentation Guidelines

## 1. Pure-API Portal Boundary (Non-Negotiable)
- **UniSeerr mounts `/config` ONLY.** Zero `/data` mounts, zero downloaders, zero archive extractors, zero `ffmpeg`/`7zip`/`bsdtar`/`unisource`/WebKitGTK/Rust/JVM, zero gray-area site scrapers, zero Prowlarr/SABnzbd/qBittorrent logic.
- All media acquisition is delegated via API to external `*arr` services: **Radarr v3** (Movies), **Sonarr v3 / Whisparr v3 / Scryer GraphQL** (TV & Anime), **Inkarr** (Manga/Comics/Doujinshi via Fulfillment Protocol v1), and **Phonarr** (Audio/Voiceworks/ASMR via Fulfillment Protocol v1).
- Built-in catalogs are strictly clean public/retail APIs: **TMDB v3**, **AniList GraphQL**, and read-only **DLsite Python extension** (with per-user session sync to configured Inkarr & Phonarr instances).

## 2. Architecture & Security Invariants
- Strict one-way layering: `domain/` → `config/` → `storage/` → `clients/` → `services/` → `routes/` → `app.dart`.
- Collision-free media keys: `(media_type, provider_id, external_id)` everywhere.
- Single `AdultPolicy` (`effectiveAllowAdult = settings.allowAdultContent && principal.allowAdult`) enforced across Discover, Recently Added, Omnisearch, Library, Watch Rules, Cover Proxy, Webhooks, and Notifications.
- Multi-user RBAC (Admin/User, per-user quotas, local Argon2id via `Argon2FfiHasher`, OIDC 1.0 PKCE S256 with browser-binding cookie + `(issuer, sub)` keying + JWKS verification, fail-closed `AUTH_MODE=external` with `TRUSTED_PROXIES` + strict `Remote-User`, constant-time `X-Api-Key`).
- Instance-bound Fulfillment v1 push webhooks (`POST /api/v1/webhooks/fulfillment/{instanceId}`) verified via `HmacWebhookSigner` + 300s replay window + `fulfillment_instance_id == instanceId`.
- Authenticated zero-CDN `/api-docs` + `/swagger-ui/<file>` + `docs/api/openapi.yaml` verified by `verifyOpenApiRouteCoverage`.
- Never commit private hostnames, LAN/Tailscale IPs, personal emails, local paths, or real credentials.
