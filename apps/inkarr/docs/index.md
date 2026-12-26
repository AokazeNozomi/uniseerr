# Inkarr

!!! warning "Beta Status"
    Inkarr is currently in **beta**. Features, configuration defaults, and API schemas may change before v1.0.

**Inkarr** is a self-hosted, zero-scraper Manga, Comics, and Doujinshi acquisition, CBZ packaging, and metadata hydration `*arr` service implementing Fulfillment Protocol v1.

## Architecture at a Glance

- **`inkarr` (Core Server, port `8092`)**: Hosts the React 19 web UI, self-hosted Swagger UI (`/api-docs`), SQLite state, Prowlarr and download-client ingestion, `7zip`/`libarchive-tools` streaming `.cbz` packaging and `ComicInfo.xml` injection, scoped AniList hydration, clean retail DLsite integration, and Komga refresh. Contains **zero** WebKitGTK, Rust, or JVM dependencies.
- **`inkarr-runner` (Isolated Sidecar, port `8093`)**: Executes user-added community repositories via `AokazeNozomi/unisource` (`aidoku`, `paperback`, `mangayomi`, and opt-in `tachi`) with **zero** `/config` or `/data` mounts, `read_only: true` root filesystem, DNS-pinned egress enforcement, and strict host-side SHA-256 `UnisourceTrustGate` checks.

## Quick Links

- [Installation & Docker Compose](getting-started/installation.md)
- [Integrations & Komga](configuration/integrations.md)
- [Extensions & `UnisourceTrustGate`](configuration/extensions.md)
- [API Overview & Self-Hosted Swagger UI](api/overview.md)

## Built-in provider runtime

Prowlarr, SABnzbd, qBittorrent, Komga, and Fulfillment webhook integrations use direct Dart `ServiceHttpClient` clients. The built-in JavaScript catalog provider (`anilist.js`) shares four Dart worker isolates. Each active provider has its own QuickJS-ng runtime. Calls use fresh contexts and yield while the app handles HTTP and credentials. Requests to different hosts can overlap. Idle runtimes expire after five minutes. A native engine crash can affect the app. Source builds require a C compiler. Community extensions continue to run in the separate sidecar.

### Python provider runtime

Docker bundles Python 3.13, `dlsite-async==1.1.0` and `curl-cffi==0.17.1`. The DLsite extension runs in a shared Python worker. Python makes native HTTPS connections. Dart checks destinations, pins public addresses and scopes credentials. Browser verification may still require user interaction.

For local development, install the pinned packages in a virtual environment and set `PROVIDER_PYTHON` to its absolute Python executable path. Without this setting the app looks for Python on PATH. There is no JavaScript fallback for a missing Python runtime. Only install trusted distribution providers. Python runs with the application's filesystem permissions.

### Bundled DLsite provider (`dlsite-async` + `curl-cffi`)

The bundled provider uses the unmodified `dlsite-async` PyPI client for public
work-code lookups. The app checks the destination address and paces requests.
The library owns the TLS connection. Public lookups carry no personal session.
Sign in on UniSeerr and choose **Sync purchase access**. Configure an API key
and HTTPS or loopback. The receiver verifies each scoped session before saving
it. Disconnect in UniSeerr to revoke it. Choose **Allow downloads** on this
instance in UniSeerr to authorize original archive transfers, or **Switch to
read-only** to revoke download access. Only purchased works with compatible
archives are eligible. Interactive receiver sign-in and manual session imports
are unavailable.
