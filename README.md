<h1 align="center">UniSeerr Suite</h1>

<p align="center">Unified monorepo for <strong>UniSeerr</strong>, <strong>Inkarr</strong>, <strong>Phonarr</strong>, and shared <code>uniseerr_core</code>.</p>

<p align="center">
  <a href="https://github.com/AokazeNozomi/uniseerr/actions/workflows/ci.yml"><img src="https://github.com/AokazeNozomi/uniseerr/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/AokazeNozomi/uniseerr/actions/workflows/docs.yml"><img src="https://github.com/AokazeNozomi/uniseerr/actions/workflows/docs.yml/badge.svg" alt="Docs" /></a>
</p>

## Layout

| Path | Package / Purpose | Documentation | Container Images |
|---|---|---|---|
| [`apps/uniseerr`](./apps/uniseerr) | **UniSeerr** — pure-API multi-media discovery & request portal (`/config` only) | [UniSeerr Docs](https://aokazenozomi.github.io/uniseerr/) | `ghcr.io/aokazenozomi/uniseerr` |
| [`apps/inkarr`](./apps/inkarr) | **Inkarr** (`inkarr` + `inkarr_runner`) — zero-scraper Manga/Comics/Doujinshi `*arr` service | [Inkarr Docs](https://aokazenozomi.github.io/uniseerr/inkarr/) | `ghcr.io/aokazenozomi/inkarr`, `ghcr.io/aokazenozomi/inkarr-runner` |
| [`apps/phonarr`](./apps/phonarr) | **Phonarr** (`phonarr` + `phonarr_runner`) — zero-scraper Audio/Voiceworks/ASMR `*arr` service | [Phonarr Docs](https://aokazenozomi.github.io/uniseerr/phonarr/) | `ghcr.io/aokazenozomi/phonarr`, `ghcr.io/aokazenozomi/phonarr-runner` |
| [`packages/uniseerr_core`](./packages/uniseerr_core) | Shared Dart security/HTTP/Fulfillment core (`uniseerr_core`), receiver boilerplate (`arr_server.dart`), and runner primitives (`arr_runner.dart`) | — | Bundled into each server/runner image |
| [`packages/uniseerr_providers`](./packages/uniseerr_providers) | Removable built-in QuickJS metadata extensions (`tmdb.js`, `anilist.js`) and packager CLI | — | Bundled into UniSeerr and Inkarr images |
| [`packages/arr-ui`](./packages/arr-ui) | Shared React app shell, queue view, HTTP client, and UI primitives for Inkarr and Phonarr frontends | — | Bundled into Inkarr/Phonarr images |
| [`tests/integration`](./tests/integration) | Real loopback multi-app integration tests (`UniSeerr` ↔ `Inkarr` ↔ `Phonarr`) | — | — |

External companion repositories remain separate: **`AokazeNozomi/unisource`** and **`AokazeNozomi/phonarr-extensions`**.

## Releases

Each app ships on its own tag namespace from this monorepo:

- `uniseerr-v*.*.*` -> `ghcr.io/aokazenozomi/uniseerr`
- `inkarr-v*.*.*` -> `ghcr.io/aokazenozomi/inkarr` and `ghcr.io/aokazenozomi/inkarr-runner`
- `phonarr-v*.*.*` -> `ghcr.io/aokazenozomi/phonarr` and `ghcr.io/aokazenozomi/phonarr-runner`

## Building Images Locally

All five Dockerfiles build from the monorepo root context:

```bash
docker build -f apps/uniseerr/Dockerfile -t uniseerr:local .
docker build -f apps/inkarr/Dockerfile -t inkarr:local .
docker build -f apps/inkarr/Dockerfile.runner -t inkarr-runner:local .
docker build -f apps/phonarr/Dockerfile -t phonarr:local .
docker build -f apps/phonarr/Dockerfile.runner -t phonarr-runner:local .
```

## Development

See [AGENTS.md](./AGENTS.md) for boundaries and verification commands.

```bash
dart pub get
dart format --output=none --set-exit-if-changed packages apps tests
dart analyze --fatal-infos
```
