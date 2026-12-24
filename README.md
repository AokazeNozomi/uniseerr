# uniseerr_core

Shared Dart foundation and JavaScript/Python provider workspace powering **UniSeerr**, **Inkarr**, and **Phonarr**.

## Packages

- **`packages/uniseerr_foundation`** — DNS-pinned SSRF-safe `PublicHttpClient`, `libargon2` FFI + isolate hashing, fail-closed reverse-proxy trust & IPv6 `/64` rate limiting, `shelf` security/CSRF middleware, secret redaction, SQLite WAL/`BEGIN IMMEDIATE` helpers, hardened `ArchiveExtractor`, Fulfillment Protocol v1 & Runner RPC v1 DTOs/clients, Prowlarr + SABnzbd + qBittorrent + `RemotePathMapper`, and OpenAPI 3.1 route-coverage verification.
- **`packages/uniseerr_foundation/lib/providers`** — removable JavaScript and Python adapters for catalog metadata, service APIs, release searches, purchase libraries and downloads.

## Provider extensions

Each installed `<id>.js` declares `// @ts-check`, JSDoc types and a synchronous generator `function* provider(operation, input)`. Its `manifest` operation returns a name and an `apps` array. The built-in runner uses four lazy Dart isolates per app host. Each provider ID maps to a single isolate and one QuickJS-ng runtime. Every invocation gets a fresh JS context and generator. Only the host performs HTTP, with at least 50 ms between request starts for a hostname. Waiting on I/O releases the worker to run other calls. Contexts are disposed when their invocation ends, including failures.

Each JavaScript runtime has a 128 MiB heap limit and 256 KiB stack limit. Each JavaScript evaluation has a two-second deadline. A worker retains up to four idle runtimes for five minutes and evicts the least recently used first. Active runtimes are never evicted. Aggregate memory scales with active providers and requests. Dart isolates cannot contain native engine crashes. Only reviewed distribution files may be installed here. Community packages still require runner admission.

A retail provider declares its HTTPS `hosts`, `cookieDomain`, optional `covers` and capabilities. Implement `browse`, `search`, `detail` and `purchases` by yielding requests with `url` and optional JSON `body`. Read the returned `status` and `body`, then return `{items: [...]} ` with external IDs, titles, media metadata and ratings. Optional `identify` maps filenames to external IDs. Implement `download` in `downloads/<id>.js` and return `{files: [{url, path}]}` with relative paths. The host validates redirects, adds scoped cookies, limits bytes and writes files. No credential fields belong in extension input. DLsite uses exact work codes for public lookup and standard purchased files only. Encrypted viewer content is excluded.

Dart builds the vendored QuickJS-ng library with a native C toolchain. For a release, run `dart run uniseerr_foundation:copy_providers DESTINATION APP` into a fresh directory. Use `uniseerr`, `inkarr` or `phonarr` for APP. Set `PROVIDER_DIRECTORY` to that immutable directory for the compiled executable. The portal package excludes acquisition scripts. Remove a provider and its optional download file before packaging to omit it. Development uses the package directory by default.

## Trusted Python providers

Add a unique `<id>.provider.json` with `runtime` set to `python`, a display name, supported `apps`, allowed `hosts` and `capabilities`. Personal stores also declare `cookieDomain`, optional `loginOrigin`, covers and media. Provide `<id>.py` with a typed async `invoke(operation, data, request)` returning the same result objects as JavaScript. The registry rejects duplicate IDs. No JavaScript wrapper is required.

The app starts a shared Python worker lazily, allows 64 outstanding operations and stops it after 15 idle seconds. Module imports are cached. Keep per-user data out of module globals. Each HTTPS hop receives a host-validated address, scoped headers and pacing permission. The worker opens the connection with `curl-cffi`, checks TLS and handles redirects explicitly. The provider submits credential field names for login and can return an opaque verification challenge. Production requires the native runtime. Tests can inject fixture responses.

Put acquisition logic in `downloads/<id>.py` and return a file plan. The host selects and validates paths before the Python transfer module writes staged files. UniSeerr omits both download modules and the download capability. Python executes with application privileges, so only reviewed distribution files belong here. Removing a provider requires removing its manifest, implementation and optional download module together.

## Development

```bash
python3 -m venv .venv
export PROVIDER_PYTHON="$PWD/.venv/bin/python"
"$PROVIDER_PYTHON" -m pip install dlsite-async==1.1.0 curl-cffi==0.17.1
dart pub get
dart analyze --fatal-infos
dart format --output=none --set-exit-if-changed .
(cd packages/uniseerr_foundation && dart test)
npx --yes --package typescript@5.9.3 tsc -p packages/uniseerr_foundation/tsconfig.json
```
