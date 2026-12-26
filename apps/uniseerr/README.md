<h1 align="center">UniSeerr</h1>

<p align="center">
  <a href="https://github.com/AokazeNozomi/uniseerr/actions/workflows/release-uniseerr.yml"><img src="https://github.com/AokazeNozomi/uniseerr/actions/workflows/release-uniseerr.yml/badge.svg" alt="Release" /></a>
  <a href="https://github.com/AokazeNozomi/uniseerr/actions/workflows/ci.yml"><img src="https://github.com/AokazeNozomi/uniseerr/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/AokazeNozomi/uniseerr/actions/workflows/docs.yml"><img src="https://github.com/AokazeNozomi/uniseerr/actions/workflows/docs.yml/badge.svg" alt="Docs" /></a>
  <a href="https://github.com/AokazeNozomi/uniseerr/pkgs/container/uniseerr"><img src="https://img.shields.io/badge/ghcr.io-uniseerr-4f46e5?logo=docker&logoColor=white" alt="GHCR Image" /></a>
</p>

> **Beta:** UniSeerr v1.0.0 is currently in beta; APIs and companion integrations are actively evolving.

**UniSeerr** is a free and open source pure-API discovery and request portal for Movies, TV, Anime, Manga/Comics, and Audio/Voiceworks. It integrates with the services you already run: **Radarr**, **Sonarr**, **Whisparr**, **Scryer**, **Inkarr**, **Phonarr**, **Jellyfin**, **Komga**, and **Shoko**.

## Current Features

- Unified discovery, omnisearch, and requests across Movies, TV, Anime, Manga, and Audio.
- Pure-API portal that mounts `/config` only and delegates acquisition to external services.
- Interactive release picker and direct deep links into Jellyfin, Komga, and Shoko.
- SFW-by-default global and per-user adult policy applied consistently across every surface.
- Local Argon2id login, OIDC 1.0 PKCE SSO, and trusted-proxy external authentication modes.
- Per-user DLsite session sync stored once and pushed to Inkarr and Phonarr instances.
- Automated watch rules with page caps, adult gating, and automatic pause protection.
- Separate SFW and Adult outbound notification webhooks with write-only secret handling.
- Capability-gated fulfillment controls for hydration, subtitles, bilingual LRC toggles, and extras.
- Authenticated zero-CDN Swagger UI API docs built into every release image.

**KeigoSub** (for automated audio subtitle generation via Phonarr) is an optional companion service currently in development and releasing soon.

With more features on the way! Check out the [documentation](https://aokazenozomi.github.io/uniseerr/) or the [issue tracker](../../issues).

## Getting Started

Download [compose.yaml](./compose.yaml) and start UniSeerr:

```bash
curl -fsSLO https://raw.githubusercontent.com/AokazeNozomi/uniseerr/main/apps/uniseerr/compose.yaml
docker compose up -d
```

Open `http://localhost:8080` to finish setup. For advanced options, see [.env.example](./.env.example).

## Support

- Bug reports and feature requests can be submitted via [GitHub Issues](../../issues).
- Full guides live in the [UniSeerr Documentation](https://aokazenozomi.github.io/uniseerr/).

## Contributing

Contributions are welcome! To run checks locally:

```bash
dart analyze && dart test
cd frontend && npm ci && npm test && npm run build
```

## Built-in providers

### Python provider runtime

Docker bundles Python 3.13, `dlsite-async==1.1.0` and `curl-cffi==0.17.1`. The DLsite extension runs in a shared Python worker. Python makes native HTTPS connections. Dart checks destinations, pins public addresses and scopes credentials. Browser verification may still require user interaction.

For local development, install the pinned packages in a virtual environment and set `PROVIDER_PYTHON` to its absolute Python executable path. Without this setting the app looks for Python on PATH. There is no JavaScript fallback for a missing Python runtime. Only install trusted distribution providers. Python runs with the application's filesystem permissions.

Self-hosted service integrations (Radarr, Sonarr/Whisparr, Scryer, Jellyfin, Komga, Shoko, and Fulfillment Protocol v1) use direct Dart `ServiceHttpClient` clients. External catalog and retail adapters (`tmdb.js`, `anilist.js`, and the DLsite Python extension) are removable extensions distributed with `uniseerr_core`. Dart builds the vendored QuickJS-ng library with a native C toolchain. Built-in JavaScript providers share four lazy Dart worker isolates, with a separate runtime per active provider and a fresh context per call. Node is only needed for frontend tooling. Docker includes an app-specific, read-only set of scripts under `/app/providers`. Keep this directory separate from user-controlled configuration. Community extensions use the existing runner trust checks.

Upgrade UniSeerr, Inkarr and Phonarr together. Public DLsite lookup accepts an exact work code. Sign in through UniSeerr and choose **Sync purchase access** for compatible receivers. Purchase sync is read-only and preserves existing download permissions. Choose **Allow downloads** on an individual receiver to authorize purchased originals, or **Switch to read-only** to revoke download access while keeping purchase lookup. Verification codes remain unavailable with the pinned `dlsite-async` release.

For providers supporting sign-in, open **Account → Personal provider session** over HTTPS or localhost. Enter the provider login ID and password. If asked, enter the verification code within five minutes. Each challenge is single-use. UniSeerr submits credentials to the extension's declared HTTPS login origin and verifies access before saving and syncing the session. Only use this form on a trusted UniSeerr server.
