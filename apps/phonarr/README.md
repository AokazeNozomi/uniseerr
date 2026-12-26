<h1 align="center">Phonarr</h1>
<p align="center">Zero-scraper Audio, Voiceworks, and ASMR acquisition and post-processing.</p>

<p align="center">
  <a href="https://github.com/AokazeNozomi/uniseerr/actions/workflows/ci.yml"><img src="https://github.com/AokazeNozomi/uniseerr/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/AokazeNozomi/uniseerr/actions/workflows/docs.yml"><img src="https://github.com/AokazeNozomi/uniseerr/actions/workflows/docs.yml/badge.svg" alt="Docs" /></a>
  <a href="https://aokazenozomi.github.io/uniseerr/phonarr/"><img src="https://img.shields.io/badge/docs-mkdocs--material-6366f1" alt="Documentation" /></a>
  <a href="https://github.com/AokazeNozomi/uniseerr/pkgs/container/phonarr"><img src="https://img.shields.io/badge/ghcr.io-phonarr-4f46e5?logo=docker&logoColor=white" alt="GHCR Image" /></a>
</p>

> **Beta:** Phonarr is in active beta development. APIs, extension manifests, and configuration keys may evolve before v1.0.

**Phonarr** is a free, open source, zero-scraper *arr application for Audio, Voiceworks, and ASMR acquisition and post-processing. It integrates with the services you already run: **[Prowlarr](https://prowlarr.com/)**, **[SABnzbd](https://sabnzbd.org/)**, **[qBittorrent](https://www.qbittorrent.org/)**, **[Jellyfin](https://jellyfin.org/)**, and optionally **[KeigoSub](https://aokazenozomi.github.io/uniseerr/phonarr/configuration/integrations/#keigosub-optional)** (an optional companion AI subtitle service currently in development and releasing soon).

## Current Features

- Zero built-in gray-area scrapers; uses Prowlarr, clean retail DLsite metadata, and sandboxed external extensions.
- Isolated QuickJS-ng runner sidecar with no config or media mounts and strict host allowlists.
- SHA-256 trust gate requiring explicit approval before new or updated extension bundles can run.
- Lossless-first audio imports with automatic WAV-to-FLAC transcoding and script preservation.
- Extras gallery modal with safe raster previews, direct downloads, and CBZ export to your Doujinshi library.
- Optional KeigoSub controls for one-click subtitle generation and English or bilingual LRC switching.
- Interactive release search, request cancellation, and live queue monitoring in a dark-mode web UI.
- Self-hosted zero-CDN Swagger UI API reference built directly into `/api-docs`.
- Lean multi-arch container images for both `linux/amd64` and `linux/arm64`.

## Getting Started

Download [compose.yaml](./compose.yaml) and start Phonarr with its isolated extension runner:

```bash
curl -fsSLO https://raw.githubusercontent.com/AokazeNozomi/uniseerr/main/apps/phonarr/compose.yaml
export RUNNER_TOKEN="$(openssl rand -hex 32)"
docker compose up -d
```

Open `http://localhost:8090` to create your admin account. See [.env.example](./.env.example) and the [documentation site](https://aokazenozomi.github.io/uniseerr/phonarr/) for optional integrations and proxy settings.

## Documentation

- [Installation & Compose Setup](./docs/getting-started/installation.md)
- [Integrations & KeigoSub](./docs/configuration/integrations.md)
- [Extensions & Trust Gate](./docs/configuration/extensions.md)
- [API Overview & `/api-docs`](./docs/api/overview.md)

## Support

- Bug reports and feature requests can be submitted via [GitHub Issues](../../issues).

## Contributing

Contributions are welcome! To run checks locally:

```bash
dart format --output=none --set-exit-if-changed apps/phonarr && dart analyze --fatal-infos apps/phonarr/server apps/phonarr/runner
(cd apps/phonarr/server && dart test) && (cd apps/phonarr/runner && dart test)
(cd frontend && npm ci && npm test && npm run build)
```

## License

See the repository for license details.

## Built-in providers

Catalog and acquisition adapters are removable JavaScript and Python extensions distributed with `uniseerr_core`. Dart builds the vendored QuickJS-ng library with a native C toolchain. Built-in JavaScript providers share four lazy Dart worker isolates, with a separate runtime per active provider and a fresh context per call. Node is only needed for frontend tooling. Docker includes an app-specific, read-only set of scripts under `/app/providers`. Keep this directory separate from user-controlled configuration. Community extensions use the existing runner trust checks.

Upgrade UniSeerr, Inkarr and Phonarr together. Public DLsite lookup accepts an exact work code. Sign in through UniSeerr and choose **Sync purchase access** for compatible receivers. Purchase sync is read-only and preserves existing download permissions. Choose **Allow downloads** on this receiver to authorize purchased originals, or **Switch to read-only** to revoke download access while keeping purchase lookup. Verification codes remain unavailable with the pinned `dlsite-async` release.
