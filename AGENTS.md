# AGENTS.md — UniSeerr Monorepo Engineering & Documentation Guidelines

Monorepo housing **UniSeerr** (`apps/uniseerr`), **Inkarr** (`apps/inkarr/{server,runner,frontend}`), **Phonarr** (`apps/phonarr/{server,runner,frontend}`), shared Dart core, runner, receiver, and external providers (`packages/uniseerr_core`), and shared `*arr` frontend shell/queue/HTTP/UI primitives (`packages/arr-ui`).

## 1. Global Security & Legal Invariants
- **Strict legal cleanliness:** Zero gray-area site scrapers, zero DRM circumvention or image tile descrambling, zero private hostnames/LAN/Tailscale IPs, personal emails, local paths, or real credentials.
- **No non-universal abbreviations** in identifiers, types, or logs. No sprawling private helper chains or part files.
- **Fail-closed security:** DNS-pinned `PublicHttpClient` (blocking RFC1918, loopback, link-local, CGNAT `100.64.0.0/10`, IPv4-mapped IPv6, unique-local IPv6, and cross-origin redirect credential leaks), fail-closed `TRUSTED_PROXIES`, IPv6 `/64` rate limiting, constant-time secret comparison, `libargon2` via `dart:ffi` + `Isolate.run`, strict archive preflight.

## 2. Per-Package Boundaries

### `packages/uniseerr_core`
- Strict one-way layering: `errors/` & `security/` -> `storage/` & `files/` -> `fulfillment/`, `indexers/`, `openapi/`.
- `arr_server.dart` holds shared Inkarr/Phonarr receiver server boilerplate and `arr_runner.dart` holds shared runner host/HTTP/stage/preflight primitives; neither may ever be exported from `uniseerr_core.dart` or imported by `apps/uniseerr/`.
- Self-hosted `*arr` and media-server integrations (`radarr`, `sonarr`/`whisparr`, `scryer`, `jellyfin`, `komga`, `shoko`, `prowlarr`, `sabnzbd`, `qbittorrent`, Fulfillment v1) use direct Dart `ServiceHttpClient` clients with zero internal JS shims.
- Bundled JavaScript and Python providers are strictly external catalogs/extensions (`tmdb.js`, `anilist.js`, and the DLsite Python extension), packaged via `dart run uniseerr_core:copy_providers <dest> <app>`.

### `apps/uniseerr` (Pure-API Portal Boundary — Non-Negotiable)
- **UniSeerr mounts `/config` ONLY.** Zero `/data` mounts, zero downloaders, zero archive extractors, zero `ffmpeg`/`7zip`/`bsdtar`/`unisource`/WebKitGTK/Rust/JVM, zero gray-area site scrapers, zero Prowlarr/SABnzbd/qBittorrent logic.
- All media acquisition is delegated via API to external `*arr` services: **Radarr v3**, **Sonarr v3 / Whisparr v3 / Scryer GraphQL**, **Inkarr**, and **Phonarr** (Fulfillment Protocol v1).
- Built-in catalogs are strictly clean public/retail APIs: **TMDB v3**, **AniList GraphQL**, and read-only **DLsite Python extension** (with per-user session sync to configured Inkarr & Phonarr instances).
- Strict one-way layering: `domain/` -> `config/` -> `storage/` -> `clients/` -> `services/` -> `routes/` -> `app.dart`.
- Collision-free media keys `(media_type, provider_id, external_id)` and single `AdultPolicy` (`effectiveAllowAdult = settings.allowAdultContent && principal.allowAdult`) enforced across every surface.
- Multi-user RBAC, OIDC 1.0 PKCE S256, fail-closed `AUTH_MODE=external`, constant-time `X-Api-Key`, instance-bound Fulfillment v1 webhooks with 300s replay window, and zero-CDN `/api-docs` verified by `verifyOpenApiRouteCoverage`.

### `apps/inkarr`
- Zero built-in gray-area scrapers or DRM circumvention in `server` or `runner`.
- All third-party manga/comics/doujinshi adapters are user-added community repositories loaded through `AokazeNozomi/unisource` inside the isolated `inkarr-runner` sidecar and gated by SHA-256 / signing-key `UnisourceTrustGate`.
- Keep `apps/inkarr/server` free of `unisource`, WebKitGTK, Rust, and JVM dependencies.
- `inkarr-runner` runs `read_only: true`, zero `/config` or `/data` mounts, `65532:65532`, `X-Runner-Token` constant-time auth, `PublicHttpClient`, mandatory `UnisourceTrustGate`, optional `ALLOW_JVM_EXTENSIONS` toggle + static JVM bytecode deny-list.
- Streaming `.cbz` packaging and `ComicInfo.xml` injection with atomic `0664`/`0775` (`1000:10000`) permissions.

### `apps/phonarr`
- Zero built-in gray-area scrapers: core ships with Prowlarr + SABnzbd/qBittorrent, clean retail DLsite Python extension, and Aidoku-modeled `.px` JS extension host (`phonarr_runner`) admitted strictly via SHA-256 `TrustGate`.
- No WebKitGTK or Rust in Phonarr (`ffmpeg`, `flac`, `7zip`, `libarchive-tools` in server; QuickJS-ng only in runner).
- `phonarr-runner` mounts zero `/config` or `/data`, runs `read_only: true`, enforces DNS-pinned `PublicHttpClient` + `allowedHosts`, and streams fetched media back via authenticated `fetch_media`.
- **KeigoSub** is an optional companion AI subtitle service currently in development and releasing soon.

## 3. Documentation Sync
- Keep each app's `docs/api/openapi.yaml` synced with all registered `shelf` routes (enforced by `verifyOpenApiRouteCoverage` tests) and its per-app MkDocs docs (`apps/<app>/docs/`, `apps/<app>/mkdocs.yml`, `.env.example`, `compose.yaml`) updated in the same commit.
- All `.github/workflows/*.yml` actions must be pinned to 40-char commit SHAs with trailing `# vX.Y.Z` comments and target Node 24+ (kept current by `.github/dependabot.yml` and enforced by `scripts/check_workflow_actions.py`).

## 4. Verification Before Committing
```bash
dart pub get
dart format --output=none --set-exit-if-changed packages apps
dart analyze --fatal-infos
(cd packages/uniseerr_core && dart test)
(cd apps/uniseerr && dart test)
(cd apps/inkarr/server && dart test) && (cd apps/inkarr/runner && dart test)
(cd apps/phonarr/server && dart test) && (cd apps/phonarr/runner && dart test)
(cd packages/uniseerr_core/lib/providers && python -m mypy --ignore-missing-imports --explicit-package-bases worker.py provider_errors.py dlsite.py downloads && python -m unittest discover -s ../../test -p 'test_*.py')
python3 scripts/check_workflow_actions.py --min-node 24
npx --yes --package typescript@5.9.3 tsc -p packages/uniseerr_core/tsconfig.json
npm run typecheck --workspaces --if-present && npm test --workspaces --if-present && npm run build --workspaces --if-present
mkdocs build --strict -f apps/uniseerr/mkdocs.yml
mkdocs build --strict -f apps/inkarr/mkdocs.yml
mkdocs build --strict -f apps/phonarr/mkdocs.yml
```
