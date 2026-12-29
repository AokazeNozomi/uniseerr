# AGENTS.md — UniSeerr Monorepo Engineering & Documentation Guidelines

Monorepo housing **UniSeerr** (`apps/uniseerr`), **Inkarr** (`apps/inkarr/{server,runner,frontend}`), **Phonarr** (`apps/phonarr/{server,runner,frontend}`), shared Dart core, runner, and receiver (`packages/uniseerr_core`), removable built-in QuickJS metadata extensions (`packages/uniseerr_providers`), and shared `*arr` frontend shell/queue/HTTP/UI primitives (`packages/arr-ui`).

## 1. Global Architecture, Security & Legal Invariants
- **Standalone apps from the user's perspective:** Sharing internal code across `packages/uniseerr_core` and `packages/arr-ui` is encouraged, but **UniSeerr**, **Inkarr**, and **Phonarr** must each operate as a standalone product from the user's perspective. No app may require another app to configure, authenticate, push credentials/sessions to, or unlock features in it. UniSeerr integrates with Inkarr and Phonarr strictly as external `*arr` fulfillment services (system status, requests, webhooks), the same way it integrates with Radarr, Sonarr, and Scryer.
- **Extension-first sources:** Only **TMDB** (`tmdb.js`) and **AniList** (`anilist.js`) ship as built-in removable JavaScript metadata extensions to prove the extension model works. All content/store sources (including retail storefronts such as DLsite) are user-installed extensions added from repositories, with zero bundled Python runtime in core apps or Docker images.
- **Strict legal cleanliness:** Zero gray-area site scrapers, zero DRM circumvention or image tile descrambling, zero private hostnames/LAN/Tailscale IPs, personal emails, local paths, or real credentials.
- **No non-universal abbreviations** in identifiers, types, or logs. No sprawling private helper chains or part files.
- **Fail-closed security:** DNS-pinned `PublicHttpClient` (blocking RFC1918, loopback, link-local, CGNAT `100.64.0.0/10`, IPv4-mapped IPv6, unique-local IPv6, and cross-origin redirect credential leaks), fail-closed `TRUSTED_PROXIES`, IPv6 `/64` rate limiting, constant-time secret comparison, `libargon2` via `dart:ffi` + `Isolate.run`, strict archive preflight.

## 2. Per-Package Boundaries

### `packages/uniseerr_core`
- Strict one-way layering: `errors/` & `security/` -> `storage/` & `files/` -> `fulfillment/`, `indexers/`, `openapi/`.
- `arr_server.dart` holds shared Inkarr/Phonarr receiver server boilerplate (including the shared `KeigoSubClient`) and `arr_runner.dart` holds shared runner host/HTTP/stage/preflight primitives; neither may ever be exported from `uniseerr_core.dart` or imported by `apps/uniseerr/`.
- `FulfillmentClient` is strictly limited to 4 status/request methods (`getSystemStatus`, `createRequest`, `getRequestsStatus`, `cancelRequest`). Self-hosted `*arr` and media-server integrations (`radarr`, `sonarr`/`whisparr`, `scryer`, `jellyfin`, `komga`, `shoko`, `prowlarr`, `sabnzbd`, `qbittorrent`, Fulfillment v1) use direct Dart `ServiceHttpClient` clients with zero internal JS shims.
- Bundled JavaScript providers live in `packages/uniseerr_providers` (with the QuickJS runtime isolated from `packages/uniseerr_core`) as strictly removable metadata extensions (`tmdb.js` and `anilist.js`), packaged via `dart run uniseerr_providers:copy_providers <dest> <app>`. Zero Python runtime or bundled store adapters live in `packages/uniseerr_core` or `packages/uniseerr_providers`.

### `apps/uniseerr` (Pure-API Portal Boundary — Non-Negotiable)
- **UniSeerr mirrors Seerr and mounts `/config` ONLY.** Zero `/data` mounts, zero downloaders, zero archive extractors, zero `ffmpeg`/`7zip`/`bsdtar`/`unisource`/WebKitGTK/Rust/JVM, zero gray-area site scrapers, zero Prowlarr/SABnzbd/qBittorrent logic, zero Watch Rules, zero `/library` actions/extras proxy, and zero release picker.
- Availability sync (`POST /api/v1/library/sync`) queries Media Servers (**Jellyfin**, **Komga**, **Shoko**) only. All media acquisition is delegated via API to external `*arr` services: **Radarr v3**, **Sonarr v3 / Whisparr v3 / Scryer GraphQL**, **Inkarr**, and **Phonarr** (Fulfillment Protocol v1), with opt-in KeigoSub translation (`translate: bool` attaches the `"keigosub"` tag on Radarr/Sonarr/Whisparr/Scryer and forwards `translate` to Inkarr/Phonarr).
- Built-in Discover catalogs are strictly removable public metadata extensions: **TMDB v3** (`tmdb.js`) and **AniList GraphQL** (`anilist.js`), with zero store logins and zero Python runtime.
- Strict one-way layering: `domain/` -> `config/` -> `storage/` -> `clients/` -> `services/` -> `routes/` -> `app.dart`.
- Collision-free media keys `(media_type, provider_id, external_id)` and single `AdultPolicy` (`effectiveAllowAdult = settings.allowAdultContent && principal.allowAdult`) enforced across every surface.
- Multi-user RBAC, OIDC 1.0 PKCE S256, fail-closed `AUTH_MODE=external`, constant-time `X-Api-Key`, instance-bound Fulfillment v1 webhooks with 300s replay window, and zero-CDN `/api-docs` verified by `verifyOpenApiRouteCoverage`.

### `apps/inkarr`
- Zero built-in gray-area scrapers or DRM circumvention in `server` or `runner`.
- All third-party manga/comics/doujinshi and store adapters are user-added community repositories loaded through `AokazeNozomi/unisource` inside the isolated `inkarr-runner` sidecar and gated by SHA-256 / signing-key `UnisourceTrustGate`. Only `anilist.js` ships as a built-in removable metadata extension.
- Keep `apps/inkarr/server` free of `unisource`, WebKitGTK, Rust, Python, and JVM dependencies.
- `inkarr-runner` runs `read_only: true`, zero `/config` or `/data` mounts, `65532:65532`, `X-Runner-Token` constant-time auth, `PublicHttpClient`, mandatory `UnisourceTrustGate`, optional `ALLOW_JVM_EXTENSIONS` toggle + static JVM bytecode deny-list.
- Streaming `.cbz` packaging and `ComicInfo.xml` injection with atomic `0664`/`0775` (`1000:10000`) permissions.
- Per-extension settings (including redacted secret credentials) are configured directly in Inkarr's Extensions UI via `PUT /api/v1/extensions/{id}/settings`, and approved extensions are browsed in the built-in Browse tab.
- `X-Api-Key` access is restricted strictly to `GET /api/v1/system/status` and `/api/v1/requests*` (denying `releaseOverride` via API key and returning `403` on all other routes).
- Optional `KEIGOSUB_URL` / `KEIGOSUB_API_KEY` integration uses the shared `KeigoSubClient` in `arr_server.dart` for opt-in (`translate: true`) jobs.

### `apps/phonarr`
- Zero built-in gray-area scrapers: core ships with Prowlarr + SABnzbd/qBittorrent and an Aidoku-modeled `.px` JS extension host (`phonarr_runner`) admitted strictly via SHA-256 `TrustGate`. Zero bundled store adapters or Python runtime.
- No WebKitGTK, Python, or Rust in Phonarr (`ffmpeg`, `flac`, `7zip`, `libarchive-tools` in server; QuickJS-ng only in runner).
- `phonarr-runner` mounts zero `/config` or `/data`, runs `read_only: true`, enforces DNS-pinned `PublicHttpClient` + `allowedHosts`, and streams fetched media back via authenticated `fetch_media`.
- Per-extension settings (including redacted secret credentials) are configured directly in Phonarr's Extensions UI via `PUT /api/v1/extensions/{id}/settings`, and approved extensions are browsed in the built-in Browse tab.
- `X-Api-Key` access is restricted strictly to `GET /api/v1/system/status` and `/api/v1/requests*` (denying `releaseOverride` via API key and returning `403` on all other routes).
- **KeigoSub** is an optional companion AI subtitle service currently in development and releasing soon; Phonarr uses the shared `KeigoSubClient` in `arr_server.dart` for opt-in (`translate: true`) jobs.

## 3. Testing Philosophy
Follow [docs/architecture/TESTING.md](docs/architecture/TESTING.md):
- Default to **Testing Trophy vertical slices** (`shelf` routes -> services -> SQLite -> fake external HTTP boundary; real frontend views + hooks/React Query over fake `fetch`).
- Never write 1:1 unit tests for internal helpers or mock owned sibling subsystems; substitute only true external HTTP/OS/process boundaries.
- Zero wall-clock sleeps (`Future.delayed`, `sleep`, `setTimeout`), zero uninjected `DateTime.now()` flakes, and zero `Directory.systemTemp` leaks — use package-local `.dart_tool/test_tmp/` helpers enforced by `packages/uniseerr_core/test/architecture_policy_test.dart`.
- Reserve narrow unit tests for adversarial security/SSRF/archive-bomb/traversal/bytecode/magic-header fuzzing, binary/timestamp parsing, OpenAPI route coverage (`verifyOpenApiRouteCoverage`), and stable `@uniseerr/arr-ui` primitives.

## 4. Documentation Sync
- Keep each app's `docs/api/openapi.yaml` synced with all registered `shelf` routes (enforced by `verifyOpenApiRouteCoverage` tests) and its per-app MkDocs docs (`apps/<app>/docs/`, `apps/<app>/mkdocs.yml`, `.env.example`, `compose.yaml`) updated in the same commit.
- All `.github/workflows/*.yml` actions must be pinned to 40-char commit SHAs with trailing `# vX.Y.Z` comments and target Node 24+ (kept current by `.github/dependabot.yml`).

## 5. Verification Before Committing
```bash
dart pub get
dart format --output=none --set-exit-if-changed packages apps tests
dart analyze --fatal-infos
(cd packages/uniseerr_core && dart test)
(cd packages/uniseerr_providers && dart test)
(cd apps/uniseerr && dart test)
(cd apps/inkarr/server && dart test) && (cd apps/inkarr/runner && dart test)
(cd apps/phonarr/server && dart test) && (cd apps/phonarr/runner && dart test)
(cd tests/integration && dart test -r expanded)
npx --yes --package typescript@5.9.3 tsc -p packages/uniseerr_providers/tsconfig.json
npm run typecheck --workspaces --if-present && npm test --workspaces --if-present && npm run build --workspaces --if-present
mkdocs build --strict -f apps/uniseerr/mkdocs.yml
mkdocs build --strict -f apps/inkarr/mkdocs.yml
mkdocs build --strict -f apps/phonarr/mkdocs.yml
```
