# uniseerr_core

Shared Dart foundation and JavaScript provider workspace powering **UniSeerr**, **Inkarr**, and **Phonarr**.

## Packages

- **`packages/uniseerr_foundation`** — DNS-pinned SSRF-safe `PublicHttpClient`, `libargon2` FFI + isolate hashing, fail-closed reverse-proxy trust & IPv6 `/64` rate limiting, `shelf` security/CSRF middleware, secret redaction, SQLite WAL/`BEGIN IMMEDIATE` helpers, hardened `ArchiveExtractor`, Fulfillment Protocol v1 & Runner RPC v1 DTOs/clients, Prowlarr + SABnzbd + qBittorrent + `RemotePathMapper`, and OpenAPI 3.1 route-coverage verification.
- **`packages/uniseerr_foundation/lib/providers`** — removable JavaScript adapters for catalog metadata, service APIs, release searches, purchase libraries and downloads.

## Provider extensions

Use Node 22.13 or newer. Each installed `<id>.js` declares `// @ts-check`, JSDoc types and a synchronous generator `function* provider(operation, input)`. Its `manifest` operation returns a name and an `apps` array. A fresh restricted Node worker receives JSON over standard input for each invocation. Only reviewed distribution files may be installed here. Node's VM is not a security boundary for untrusted code. Community packages still require runner admission.

A retail provider declares its HTTPS `hosts`, `cookieDomain`, optional `covers` and capabilities. Implement `browse`, `search`, `detail` and `purchases` by yielding requests with `url` and optional JSON `body`. Read the returned `status` and `body`, then return `{items: [...]} ` with external IDs, titles, media metadata and ratings. Optional `identify` maps filenames to external IDs. Implement `download` in `downloads/<id>.js` and return `{files: [{url, path}]}` with relative paths. The host validates redirects, adds scoped cookies, limits bytes and writes files. No credential fields belong in extension input. DLsite uses exact work codes for public lookup and standard purchased files only. Encrypted viewer content is excluded.

For a release, run `dart run uniseerr_foundation:copy_providers DESTINATION APP` into a fresh directory. Use `uniseerr`, `inkarr` or `phonarr` for APP. Set `PROVIDER_DIRECTORY` to that immutable directory for the compiled executable. The portal package excludes acquisition scripts. Remove a provider and its optional download file before packaging to omit it. Development uses the package directory by default.

## Development

```bash
dart pub get
dart analyze --fatal-infos
dart format --output=none --set-exit-if-changed .
(cd packages/uniseerr_foundation && dart test)
npx --yes --package typescript@5.9.3 tsc -p packages/uniseerr_foundation/tsconfig.json
```
