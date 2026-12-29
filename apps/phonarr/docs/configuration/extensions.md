# Extensions & Trust Gate

Phonarr ships with **zero built-in gray-area scrapers**. Third-party audio adapters live in external repositories as Aidoku-modeled `.px` JavaScript bundles (`Payload/{source.json, settings.json, filters.json, main.js}`) executed inside the isolated `phonarr-runner` QuickJS-ng sidecar.

## Sandboxing Guarantees

- `phonarr-runner` mounts **zero** `/config` or `/data` volumes and runs `read_only: true` as user `65532:65532`.
- Every outbound HTTP request enforces DNS-pinned `PublicHttpClient` checks and the bundle's declared `allowedHosts` list (including across redirect hops).
- Fetched media streams back to `phonarr` core through the authenticated `/rpc/v1/media/fetch` boundary protected by `X-Runner-Token` (`RUNNER_TOKEN`).

## `UnisourceTrustGate` Approval Workflow

Every installed or updated `.px` bundle passes through `UnisourceTrustGate` before it can execute:

1. Add an extension repository URL in **Extensions** (`POST /api/v1/extensions/repos`). The repository `name` is optional — when omitted, Phonarr derives a name from the URL and replaces it with the index JSON's declared name after an automatic initial sync (returning `synced` and, on failure, `syncError` while keeping the repository row).
2. Sync the repository (`POST /api/v1/extensions/repos/{repoId}/sync`) and install a bundle (`POST /api/v1/extensions/{extensionId}/install`).
3. New bundles enter **`pending_approval`**; updated bundles whose SHA-256 digest differs from the previously approved hash enter **`digest_changed`** and fail closed.
4. Open **Review Trust Gate** to inspect:
   - Full **SHA-256 digest** (and previous approved digest if changed)
   - Declared **`allowedHosts`** egress allowlist
   - Declared **`jpProxyPolicy`** (`never`, `fallback_403_451`, or `always`)
5. Explicitly click **Approve** (`POST /api/v1/extensions/{extensionId}/approve`) to allow execution, or **Disable** (`POST /api/v1/extensions/{extensionId}/disable`) to block it.
