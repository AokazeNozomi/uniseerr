<h1 align="center">UniSeerr</h1>

<p align="center">
  <a href="https://github.com/AokazeNozomi/uniseerr/actions/workflows/release-uniseerr.yml"><img src="https://github.com/AokazeNozomi/uniseerr/actions/workflows/release-uniseerr.yml/badge.svg" alt="Release" /></a>
  <a href="https://github.com/AokazeNozomi/uniseerr/actions/workflows/ci.yml"><img src="https://github.com/AokazeNozomi/uniseerr/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/AokazeNozomi/uniseerr/actions/workflows/docs.yml"><img src="https://github.com/AokazeNozomi/uniseerr/actions/workflows/docs.yml/badge.svg" alt="Docs" /></a>
  <a href="https://github.com/AokazeNozomi/uniseerr/pkgs/container/uniseerr"><img src="https://img.shields.io/badge/ghcr.io-uniseerr-4f46e5?logo=docker&logoColor=white" alt="GHCR Image" /></a>
</p>

> **Beta:** UniSeerr v1.7.0 is currently in beta; APIs and companion integrations are actively evolving.

**UniSeerr** is a free and open source pure-API discovery and request portal for Movies, TV, Anime, Manga/Comics, and Audio/Voiceworks. It integrates with the services you already run: **Radarr**, **Sonarr**, **Whisparr**, **Scryer**, **Inkarr**, **Phonarr**, **Jellyfin**, **Komga**, and **Shoko**.

## Current Features

- Unified discovery, omnisearch, and requests across Movies, TV, Anime, Manga, and Audio.
- Pure-API portal that mounts `/config` only and delegates acquisition to external services.
- Extension-only Discover catalog with direct deep links into Jellyfin, Komga, and Shoko.
- SFW-by-default global and per-user adult policy applied consistently across every surface.
- Local Argon2id login, OIDC 1.0 PKCE SSO, and trusted-proxy external authentication modes.
- Separate SFW and Adult outbound notification webhooks with write-only secret handling.
- Opt-in **KeigoSub** translation toggle (`translate: true`) per request — applies the `"keigosub"` tag on Radarr/Sonarr/Whisparr/Scryer and forwards translation intent to Inkarr and Phonarr.
- Authenticated zero-CDN Swagger UI API docs built into every release image.

**KeigoSub** (for automated translation and subtitle generation across companion services) is an optional companion service currently in development and releasing soon.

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

## Built-in metadata extensions

Self-hosted service integrations (Radarr, Sonarr/Whisparr, Scryer, Jellyfin, Komga, Shoko, and Fulfillment Protocol v1) use direct Dart `ServiceHttpClient` clients. The only bundled providers are the removable JavaScript metadata extensions `tmdb.js` and `anilist.js`, distributed with `uniseerr_core` and executed inside isolated QuickJS-ng contexts built with a native C toolchain. Node is only needed for frontend tooling. Docker copies the app's read-only metadata extensions under `/app/providers` (zero Python runtime, zero site scrapers, zero store logins in UniSeerr). Content sources are installed from user-added repositories directly inside **Inkarr** and **Phonarr**.
