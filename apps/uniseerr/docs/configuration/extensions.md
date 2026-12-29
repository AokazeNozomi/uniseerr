# Metadata Extensions & Repositories

UniSeerr populates **Discover**, **Search**, and media detail pages exclusively through QuickJS-ng JavaScript metadata extensions. Built-in extensions (**TMDB** and **AniList**) ship as removable extensions proving the exact same runtime model used by community repositories.

!!! note "Pure-API Boundary"
    Metadata extensions are read-only metadata and discovery plugins. They run inside `/config`-only UniSeerr with zero `/data` mounts, zero downloaders, zero archive extractors, and zero Python runtime. Requests continue to hand off to external `*arr` fulfillment services.

## Built-in Extensions & Removal

- **TMDB (`tmdb.js`)** — pre-seeded automatically and falls back to `TMDB_API_KEY` when no `apiKey` setting is saved in the UI.
- **AniList (`anilist.js`)** — pre-seeded automatically with zero credentials required.

Removing a built-in extension deletes its row and records a tombstone in `metadata_builtin_tombstones` so restarts will not re-add it. Administrators can re-seed missing built-ins at any time from **Extensions → Restore Built-ins** (`POST /api/v1/extensions/restore-builtins`).

## Repository Index JSON Format

Add HTTPS repository URLs in **Extensions → Repos**. The display `name` is optional — when omitted, UniSeerr derives a fallback name from the URL and replaces it with the index JSON's `name` after an automatic initial sync (returning `synced` and, if the initial fetch fails, keeping the repo row with `syncError`). UniSeerr fetches the index through DNS-pinned `PublicHttpClient` (blocking private, loopback, link-local, and CGNAT destinations), caps responses at 8 MiB and 5,000 entries, and commits each sync in a single SQLite transaction.

```json
{
  "name": "Example Metadata Repo",
  "extensions": [
    {
      "id": "example-catalog",
      "name": "Example Catalog",
      "version": "1.0.0",
      "description": "Metadata and discovery rails for example works.",
      "scriptUrl": "https://cdn.example.org/extensions/example-catalog.js",
      "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
      "contentRating": "mixed",
      "languages": ["en", "ja"],
      "media": ["manga"],
      "hosts": ["api.example.org"],
      "covers": ["covers.example.org"]
    }
  ]
}
```

## Extension Manifest Specification

Each `.js` bundle exports a manifest describing allowed hosts, cover hosts, media domains, content rating, rails, and optional settings schema:

| Field | Required | Description |
| --- | --- | --- |
| `id` | Yes | Unique lowercase extension identifier. |
| `name` | Yes | Display name shown in **Extensions** and **Discover**. |
| `version` | Yes | Version string displayed in tables and upgrade checks. |
| `description` | No | Shown inside the Trust Gate / Inspect modal. |
| `hosts` | Yes | Exact lowercase public HTTPS API hostnames (no schemes, paths, wildcards, ports, or IP literals). |
| `covers` | No | Exact lowercase public HTTPS cover hostnames allowed dynamically by `CoverStore`. |
| `media` | Yes | Supported media domains (for example `movie`, `tv`, `anime`, `manga`, `audio`). |
| `contentRating` | Yes | One of `safe`, `mixed`, or `adult` (enforced by `AdultPolicy`). |
| `languages` | No | ISO language codes used for searchable filtering in **Extensions**. |
| `rails` | No | Discover carousel definitions (`id`, `label`, `description`, `mediaType`, `sort`, `adultOnly`, `params`). |
| `settings` | No | Schema fields (`key`, `label`, `type`, `secret`, `required`, `defaultValue`, `options`, `inject`). |

## Trust Gate, Isolation & Credential Injection

1. **Pending approval on install:** Scripts install atomically with `0600` permissions under `<CONFIG_DIR>/extensions/` in a `pending_approval` disabled state.
2. **SHA-256 Trust Gate:** Administrators inspect allowed API hosts, cover hosts, and the full SHA-256 digest before calling `POST /api/v1/extensions/{id}/approve` with `expectedSha256` (verified using constant-time comparison against both the database digest and on-disk bytes).
3. **Dynamic Cover Allowlist:** `CoverStore` evaluates approved, enabled extension `covers` hosts on every outbound fetch. Disabling or removing an extension immediately revokes its cover host.
4. **Dart-side secret injection:** Secret fields with `inject` (`kind`: `query`, `header`, or `cookie`; optional `hosts` subset of `manifest.hosts`) are injected exclusively in Dart. Secret values are never passed into JavaScript `input`, are registered with `SecretRedactor`, are redacted as `[REDACTED]` on API reads (sending `[REDACTED]` preserves the stored value; `null` or `""` clears it), and echoed raw or URL-encoded secrets in response bodies are rejected.
5. **Bounded execution:** Each `UniseerrApp` owns a `ProviderPool` with 4 worker isolates, idle eviction, `ProviderPool.evict(id)` on updates/disables/removals, and 4 MiB response caps.

## Discover Pagination & Fault Isolation

- `GET /api/v1/discover/providers` returns safe public metadata for enabled, approved extensions (omitting `adult` extensions and `adultOnly` rails when `effectiveAllowAdult` is `false`, and never exposing secrets, digests, URLs, or host allowlists).
- `GET /api/v1/discover` supports `railOffset` and `railLimit` (default `6`, max `24`), executes up to `4` extensions concurrently with a `6s` per-extension timeout, and reports partial failures in `failedProviders` alongside `providerCounts`, `totalRails`, and `hasMoreRails`.

## 18+ Extension Gating, Sign-In & Egress Proxy

- **Adult gating:** Installed extensions and repository entries with `contentRating: "adult"` are hidden and rejected across list, sync, install, approve, update, auth, and settings endpoints when `effectiveAllowAdult` is `false`.
- **Account sign-in & cookie fallback:** Extensions declaring `manifest.auth.login` expose `POST /api/v1/extensions/{id}/auth/login` and `POST /api/v1/extensions/{id}/auth/logout`, storing only the resulting session cookie header (never raw passwords). If sign-in returns `422` (for example, when an interactive challenge is required), administrators can paste a `cookie_header` secret setting directly in **Extensions → Settings**.
- **Per-extension `JP_PROXY_URL` override:** When `JP_PROXY_URL` is configured on UniSeerr, extensions declaring `jpProxyPolicy` (`never`, `preferred`, `always`) follow that policy by default; `PATCH /api/v1/extensions/{id}` accepts `useProxy: true | false | null` (`true` = always proxy, `false` = direct, `null` = manifest default).
