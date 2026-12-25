# AGENTS.md — Phonarr Engineering & Documentation Guidelines

## 1. Legal & Sandboxing Boundaries
- **Zero built-in gray-area scrapers:** Core ships with Prowlarr + SABnzbd/qBittorrent, clean retail DLsite Python extension, and an Aidoku-modeled `.px` JS extension host (`phonarr_runner`). All third-party audio site adapters live in external extension repositories (e.g., `phonarr-extensions`) admitted strictly via SHA-256 `TrustGate`.
- **No WebKitGTK / Rust in Phonarr:** Keep `phonarr` and `phonarr-runner` lean (`ffmpeg`, `flac`, `7zip`, `libarchive-tools` in core; QuickJS-ng only in runner).
- **Runner isolation:** `phonarr-runner` mounts zero `/config` or `/data`, runs `read_only: true`, enforces DNS-pinned `PublicHttpClient` + `allowedHosts`, and streams fetched media back via authenticated `fetch_media`.

## 2. Documentation Sync (Mandatory on Every Change)
- Keep `docs/api/openapi.yaml` synced with all registered `shelf` routes (enforced by `verifyOpenApiRouteCoverage` tests) and MkDocs Material docs (`docs/`, `mkdocs.yml`, `.env.example`, `compose.yaml`) updated in the same commit.
- Note that **KeigoSub** is an optional companion AI subtitle service currently in development by the author and releasing soon.
- Never commit private hostnames, LAN/Tailscale IPs, personal emails, or real credentials.

## 3. Verification
```bash
dart format --output=none --set-exit-if-changed packages
dart analyze --fatal-infos packages/phonarr_core packages/phonarr_runner
(cd packages/phonarr_core && dart test) && (cd packages/phonarr_runner && dart test)
(cd frontend && npm ci && npm test && npm run build)
mkdocs build --strict
```
