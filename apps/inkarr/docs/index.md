# Inkarr

!!! warning "Beta Status"
    Inkarr is currently in **beta**. Features, configuration defaults, and API schemas may change before v1.0.

**Inkarr** is a self-hosted, zero-scraper Manga, Comics, and Doujinshi acquisition, CBZ packaging, and metadata hydration `*arr` service implementing Fulfillment Protocol v1.

## Architecture at a Glance

- **`inkarr` (Core Server, port `8092`)**: Hosts the React 19 web UI, self-hosted Swagger UI (`/api-docs`), SQLite state, Prowlarr and download-client ingestion, `7zip`/`libarchive-tools` streaming `.cbz` packaging and `ComicInfo.xml` injection, scoped AniList hydration (`anilist.js`), and Komga refresh. Contains **zero** Python, WebKitGTK, Rust, or JVM dependencies.
- **`inkarr-runner` (Isolated Sidecar, port `8093`)**: Executes user-added community repositories via `AokazeNozomi/unisource` (`aidoku`, `paperback`, `mangayomi`, and opt-in `tachi`) with **zero** `/config` or `/data` mounts, `read_only: true` root filesystem, DNS-pinned egress enforcement, and strict host-side SHA-256 `UnisourceTrustGate` checks.

## Quick Links

- [Installation & Docker Compose](getting-started/installation.md)
- [Integrations & Komga](configuration/integrations.md)
- [Extensions & `UnisourceTrustGate`](configuration/extensions.md)
- [API Overview & Self-Hosted Swagger UI](api/overview.md)

## Built-in metadata extension & community sources

Prowlarr, SABnzbd, qBittorrent, Komga, and Fulfillment webhook integrations use direct Dart `ServiceHttpClient` clients. The only built-in removable extension is **`anilist.js`** (metadata only), which shares four Dart worker isolates backed by QuickJS-ng runtimes with fresh contexts per call and a five-minute idle expiry. Source builds require a C compiler.

All content and store sources are installed from user-added repositories under **Extensions**, gated by SHA-256 `UnisourceTrustGate` verification inside `inkarr-runner`. Configure per-extension settings (including redacted secret credentials) directly in the **Extension Settings** modal, then discover and queue works from the **Browse** tab.
