# Phonarr

!!! warning "Beta Status"
    Phonarr is currently in **beta**. Features, configuration defaults, and API schemas may change before v1.0.

**Phonarr** is a self-hosted, zero-scraper Audio, Voiceworks, and ASMR acquisition and post-processing `*arr` service implementing Fulfillment Protocol v1.

## Architecture at a Glance

- **`phonarr` (Core Server, port `8090`)**: Hosts the React 19 web UI, self-hosted Swagger UI (`/api-docs`), SQLite state, Prowlarr and download-client ingestion, `ffmpeg`/`flac`/`7zip`/`libarchive-tools` post-processing, extras CBZ export, and the optional KeigoSub client.
- **`phonarr-runner` (Isolated Sidecar, port `8091`)**: A minimal QuickJS-ng JavaScript runtime container with **zero** `/config` or `/data` mounts, `read_only: true` root filesystem, DNS-pinned egress enforcement, and strict per-extension `allowedHosts` checks.

## Optional Companion: KeigoSub

!!! note "KeigoSub Availability"
    **KeigoSub** is an optional companion AI subtitle service currently in development and releasing soon. Phonarr runs completely standalone without it; once configured, the Library view enables one-click subtitle generation and English/Bilingual `.lrc` switching.

## Lossless imports

With **Prefer lossless** enabled, Phonarr keeps each distinct mix and bonus
track. When a mix has matching WAV and MP3 copies, Phonarr imports the WAV
once. This also applies to paired folders such as `wav(no_se)` and
`mp3(no_se)`. Disable the preference to import both formats.

## Quick Links

- [Installation & Docker Compose](getting-started/installation.md)
- [Integrations & KeigoSub](configuration/integrations.md)
- [Extensions & `UnisourceTrustGate`](configuration/extensions.md)
- [API Overview & Self-Hosted Swagger UI](api/overview.md)

## Integrations & extensions

Prowlarr, SABnzbd, qBittorrent, Jellyfin, KeigoSub, and Fulfillment webhook integrations use direct Dart `ServiceHttpClient` clients. Phonarr bundles zero store adapters and zero Python runtime. All catalog and store sources are installed from user-added `.px` repositories under **Extensions**, gated by SHA-256 `TrustGate` verification inside the isolated `phonarr-runner` QuickJS-ng sidecar. Configure per-extension settings (including redacted secret credentials) in the **Extension Settings** modal, then discover and queue works from the **Browse** tab.
