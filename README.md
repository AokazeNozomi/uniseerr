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

Add a unique `<id>.provider.json` with `runtime` set to `python`, `transport` set to `library`, a display name, supported `apps`, allowed `hosts` and `capabilities`. Personal stores also declare `cookieDomain`, optional `loginOrigin`, covers, media, `portalAccount` and `receiverAccount`. Provide `<id>.py` with typed async `invoke(operation, data, permit)` and `account(operation, data, private, permit)` entry points returning the same result objects as JavaScript. The registry rejects duplicate IDs. No JavaScript wrapper is required.

The app starts a shared Python worker lazily, allows 64 outstanding operations and stops it after 15 idle seconds. Module imports are cached. Keep per-user data out of module globals. A `transport` value of `library` gives the extension a public-address permit callback containing no cookies or HTTP response. The extension must apply the permit to its library's own client, enforce size and time limits, and refuse redirects. Production requires the native runtime.

Put acquisition logic in `downloads/<id>.py` with an async `originals(operation, data, private, permit, account, media)` entry point. Only `inkarr` and `phonarr` receive download modules and the `download` capability. UniSeerr omits both download modules and the `download` capability. Python executes with application privileges, so only reviewed distribution files belong here. Removing a provider requires removing its manifest, implementation and optional download module together.

### Bundled DLsite provider (`dlsite-async` + `curl-cffi`)

Run `dart run uniseerr_foundation:copy_providers <output> <app>` into an empty output directory with `uniseerr`, `inkarr` or `phonarr`. Set `PROVIDER_DIRECTORY` to that bundle for compiled executables.

The bundle supports public work-code lookups and identification via unmodified `dlsite-async`. Only the UniSeerr package enables the manifest's portal account operations (`login`, `verifySession`, `purchases`). The worker passes credentials on a private channel to `PlayAPI.login` and validates purchase access on a fresh client. Two-factor verification code continuation is not supported in the pinned `dlsite-async` release. The portal saves separate Play and storefront scopes in its private session. Purchase sync sends only Play cookies using `verified-v1`. Each receiver checks purchase access before atomic replacement. Restart, replacement and disconnect invalidate stale writes. Neither receiver accepts sign-in credentials.

An explicit `originals-v1` grant for one receiver adds storefront access. The receiver verifies the account page and checks ownership and media type before streaming original archives directly with `curl-cffi`. Archive format (`.zip`, `.rar`, `.7z`) is detected from magic bytes before reserving and writing the staged file. The storefront jar stays on `www.dlsite.com`. A secure work-specific token issued in the download redirect can travel one hop to `download.dlsite.com`. The extension checks the work, filename and expiration before sending it. The delivery server validates the signature. Signed links and delivery tokens stay inside the operation. Host callbacks authorize origins and select local archive names. UniSeerr omits the download module. Login redirects are restricted to pinned HTTPS hosts. Other library calls reject redirects.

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
