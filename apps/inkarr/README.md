<h1 align="center">Inkarr</h1>
<p align="center">Zero-scraper Manga, Comics, and Doujinshi acquisition, CBZ packaging, and metadata hydration.</p>

<p align="center">
  <a href="https://github.com/AokazeNozomi/uniseerr/actions/workflows/ci.yml"><img src="https://github.com/AokazeNozomi/uniseerr/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/AokazeNozomi/uniseerr/actions/workflows/docs.yml"><img src="https://github.com/AokazeNozomi/uniseerr/actions/workflows/docs.yml/badge.svg" alt="Docs" /></a>
  <a href="https://aokazenozomi.github.io/uniseerr/inkarr/"><img src="https://img.shields.io/badge/docs-mkdocs--material-6366f1" alt="Documentation" /></a>
  <a href="https://github.com/AokazeNozomi/uniseerr/pkgs/container/inkarr"><img src="https://img.shields.io/badge/ghcr.io-inkarr-4f46e5?logo=docker&logoColor=white" alt="GHCR Image" /></a>
</p>

> **Beta:** Inkarr is in active beta development. APIs, extension manifests, and configuration keys may evolve before v1.0.

**Inkarr** is a free, open source, zero-scraper *arr application for Manga, Comics, and Doujinshi acquisition, packaging, and metadata hydration built on Fulfillment Protocol v1. It integrates with the services you already run: **[Prowlarr](https://prowlarr.com/)**, **[SABnzbd](https://sabnzbd.org/)**, **[qBittorrent](https://www.qbittorrent.org/)**, **[Komga](https://komga.org/)**, and user-added multi-ecosystem repositories via **`AokazeNozomi/unisource`**.

## Current Features

- Zero built-in gray-area scrapers or DRM circumvention; relies on Prowlarr, clean retail DLsite metadata, and sandboxed external extensions.
- Isolated multi-ecosystem runner sidecar (`aidoku`, `paperback`, `mangayomi`, and opt-in `tachi` catalog discovery, signing-key pinning, and static bytecode scanning fail-closed behind `ALLOW_JVM_EXTENSIONS=false`; full JVM worker execution is experimental/deferred) with zero `/config` or `/data` mounts.
- Mandatory SHA-256 `UnisourceTrustGate` requiring explicit approval (digest, previous digest, ecosystem, version, languages, and content rating) before bundles execute.
- Streaming `.cbz` packaging and `ComicInfo.xml` injection with one-click re-injection and library rescanning.
- Scoped AniList metadata hydration and canonical ID tracking directly in the Library view.
- Interactive Prowlarr manga/comics search, request cancellation, and live queue monitoring in a dark-mode web UI.
- Self-hosted zero-CDN Swagger UI API reference built directly into `/api-docs`.
- Lean multi-arch container images for both `linux/amd64` and `linux/arm64` based on `debian:trixie-slim`.

## Getting Started

Download [compose.yaml](./compose.yaml), generate and export a `RUNNER_TOKEN`, and start Inkarr with its isolated extension runner:

```bash
curl -fsSLO https://raw.githubusercontent.com/AokazeNozomi/uniseerr/main/apps/inkarr/compose.yaml
export RUNNER_TOKEN="$(openssl rand -hex 32)"
docker compose up -d
```

Open `http://localhost:8092` to create your admin account. See [.env.example](./.env.example) and the [documentation site](https://aokazenozomi.github.io/uniseerr/inkarr/) for optional integrations, reverse-proxy SSO, and runner hardening.

## Documentation

- [Installation & Compose Setup](./docs/getting-started/installation.md)
- [Integrations & Komga](./docs/configuration/integrations.md)
- [Extensions & Trust Gate](./docs/configuration/extensions.md)
- [API Overview & `/api-docs`](./docs/api/overview.md)

## Support

- Bug reports and feature requests can be submitted via [GitHub Issues](../../issues).

## Contributing

Contributions are welcome! To run checks locally:

```bash
dart format --output=none --set-exit-if-changed apps/inkarr && dart analyze --fatal-infos apps/inkarr/server apps/inkarr/runner
(cd apps/inkarr/server && dart test) && (cd apps/inkarr/runner && dart test)
(cd frontend && npm ci && npm test && npm run build)
```

## License

See the repository for license details.

## Built-in providers

Prowlarr, SABnzbd, qBittorrent, Komga, and Fulfillment webhook integrations use direct Dart `ServiceHttpClient` clients. External catalog and retail adapters (`anilist.js` and the DLsite Python extension) are removable extensions distributed with `uniseerr_core`. Dart builds the vendored QuickJS-ng library with a native C toolchain. Built-in JavaScript providers share four lazy Dart worker isolates, with a separate runtime per active provider and a fresh context per call. Node is only needed for frontend tooling. Docker includes an app-specific, read-only set of scripts under `/app/providers`. Keep this directory separate from user-controlled configuration. Community extensions use the existing runner trust checks.

Upgrade UniSeerr, Inkarr and Phonarr together. Public DLsite lookup accepts an exact work code. Sign in through UniSeerr and choose **Sync purchase access** for compatible receivers. Purchase sync is read-only and preserves existing download permissions. Choose **Allow downloads** on this receiver to authorize purchased originals, or **Switch to read-only** to revoke download access while keeping purchase lookup. Verification codes remain unavailable with the pinned `dlsite-async` release.
