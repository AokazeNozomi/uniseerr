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

## Built-in provider runtime

Built-in JavaScript providers share four Dart worker isolates. Each active provider has its own QuickJS-ng runtime. Calls use fresh contexts and yield while the app handles HTTP and credentials. Requests to different hosts can overlap. Idle runtimes expire after five minutes. A native engine crash can affect the app. Source builds require a C compiler. Community extensions continue to run in the separate sidecar.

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
