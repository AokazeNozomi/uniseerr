# Testing Philosophy

UniSeerr favors a **vertical-slice, integration-first ("Testing Trophy")** approach across `packages/uniseerr_core`, `packages/arr-ui`, `apps/uniseerr`, `apps/inkarr` (`server`, `runner`, `frontend`), and `apps/phonarr` (`server`, `runner`, `frontend`).

The goal is high-signal tests that catch real regressions at subsystem seams without slowing down refactors or feature work.

## Core principles

1. **Test whole journeys across real subsystems.**
   Default to multi-subsystem vertical slices using tiny synthetic fixtures inside package-local temp directories (`.dart_tool/test_tmp/`). On the backend, exercise real `shelf` routes, middleware, services, SQLite schemas, archive/packaging pipelines, and wire serialization together over a fake external HTTP boundary. On the frontend, render real views with their hooks and React Query cache over a fake `fetch` boundary.

2. **Never write 1:1 unit tests for internal functions or helpers.**
   Splitting oversized modules, renaming internal classes, or reshaping helper code should break zero tests. Assert on observable contracts, HTTP status codes, persisted SQLite rows, packaged outputs, typed error codes, and accessible user-visible behavior — not private call choreography or internal prose.

3. **Do not mock sibling subsystems we own.**
   Substitute only true external boundaries: remote HTTP services (Radarr, Sonarr, Whisparr, Scryer, Jellyfin, Komga, Shoko, Prowlarr, SABnzbd, qBittorrent, OIDC issuers, external extension hosts), OS processes, or optional host binaries when absent. Run our own `shelf` routers, storage layers, policy checks (`AdultPolicy`, `UnisourceTrustGate`, `TrustGate`), media-key builders, and `@uniseerr/arr-ui` components for real.

4. **Zero wall-clock flakes and zero ambient host coupling.**
   Never wait on fixed sleeps (`Future.delayed`, `sleep`, `setTimeout`) for asynchronous work; wait on explicit conditions (`Completer`, deterministic hooks, or fake clocks). Inject clocks instead of calling `DateTime.now()` directly in time-sensitive logic so tests never turn into date/clock flakes. Never leak temp directories into `Directory.systemTemp`; use package-local `.dart_tool/test_tmp/` helpers enforced by `packages/uniseerr_core/test/architecture_policy_test.dart`.

5. **Prove each invariant once at the cheapest layer that owns it.**
   Fix or update contract tests cleanly whenever intentional behavior changes, and delete brittle tests that duplicate stronger vertical-slice coverage.

## Where each kind of test belongs

| Kind | Location | What belongs here |
| --- | --- | --- |
| **Multi-subsystem vertical slices (default)** | `apps/uniseerr/test/`<br>`apps/inkarr/server/test/`, `apps/inkarr/runner/test/`<br>`apps/phonarr/server/test/`, `apps/phonarr/runner/test/`<br>`apps/*/frontend/src/**/*.test.{ts,tsx}` | End-to-end backend flows (`shelf` route -> auth/RBAC/policy -> service -> SQLite -> artifact/packaging -> fake external HTTP boundary, plus runner RPC/trust-gate flows) and frontend feature flows (real views + hooks/React Query over fake `fetch`). |
| **Targeted narrow unit tests (exceptions only)** | `packages/uniseerr_core/test/`<br>`apps/*/server/test/`, `apps/*/runner/test/` | Reserved strictly for: (a) adversarial SSRF, DNS-pinning, redirect-credential, archive-bomb, path-traversal, JVM bytecode deny-list, and magic-header fuzzing, (b) tricky binary, archive, timestamp, or media-key parsing, and (c) OpenAPI route coverage (`verifyOpenApiRouteCoverage`) and wire/schema contract round-trips. |
| **Static architecture & policy gates** | `packages/uniseerr_core/test/architecture_policy_test.dart`<br>`dart analyze --fatal-infos`<br>`tsc -p packages/uniseerr_providers/tsconfig.json`<br>`mkdocs build --strict` | Layer-boundary enforcement (e.g., `arr_server.dart`/`arr_runner.dart` isolation from `apps/uniseerr`), temp-directory containment (`.dart_tool/test_tmp/`), sleep/clock hygiene checks, OpenAPI route parity, provider TypeScript checking, and strict docs builds. |
| **Shared UI kit primitives** | `packages/arr-ui/src/*.test.tsx` | Behavior tests strictly for stable `@uniseerr/arr-ui` primitives and shared shells/modals — never duplicating full app feature journeys. |

## Guardrails against friction

- **Parameterized synthetic builders:** fixture builders accept optional overrides with valid defaults (e.g., `apps/uniseerr/test/test_support.dart`, `apps/inkarr/server/test/packaging_test_fixtures.dart`, `apps/phonarr/server/test/job_worker_fixture.dart`, `apps/*/frontend/src/test/http_fixtures.ts`) so new optional fields never break unrelated tests.
- **Standalone app isolation:** never require one app (`uniseerr`, `inkarr`, `phonarr`) to be running or configured to test another; model Fulfillment v1 webhooks and API calls through synthetic HTTP fixtures.
- **Typed assertions over prose:** assert on HTTP status codes, structured JSON fields, error codes, digests, file permissions, and ARIA/semantic labels rather than exact wording of informational messages.
- **Two-speed verification loop:** run only the touched package or workspace tests during active iteration, then run the full repository check suite before committing:
  - `dart format --output=none --set-exit-if-changed packages apps`
  - `dart analyze --fatal-infos`
  - `dart test` in `packages/uniseerr_core`, `packages/uniseerr_providers`, `apps/uniseerr`, `apps/inkarr/{server,runner}`, and `apps/phonarr/{server,runner}`
  - `npx --yes --package typescript@5.9.3 tsc -p packages/uniseerr_providers/tsconfig.json`
  - `npm run typecheck --workspaces --if-present && npm test --workspaces --if-present && npm run build --workspaces --if-present`
  - `mkdocs build --strict -f apps/<app>/mkdocs.yml` for all three apps

## Phase T — Existing test suite alignment & pruning

1. Audit existing test suites across `packages/uniseerr_core/test/`, `packages/arr-ui/src/`, `apps/uniseerr/test/`, `apps/uniseerr/frontend/src/`, `apps/inkarr/{server,runner}/test/`, `apps/inkarr/frontend/src/`, `apps/phonarr/{server,runner}/test/`, and `apps/phonarr/frontend/src/` to identify:
   - redundant 1:1 per-helper unit tests already covered by vertical-slice tests,
   - tests mocking owned sibling subsystems unnecessarily,
   - wall-clock sleeps (`Future.delayed`, `sleep`, `setTimeout`) or uninjected `DateTime.now()` calls that risk parallel-load or calendar flakes,
   - `Directory.systemTemp` usages that leave ambient state outside `.dart_tool/test_tmp/`,
   - brittle prose/layout assertions that break on benign refactors.
2. Consolidate overlapping tests into focused multi-subsystem vertical slices.
3. Remove low-value, high-friction tests once equivalent vertical-slice coverage exists, while keeping all security, SSRF, archive/traversal, bytecode deny-list, OpenAPI coverage, and static architecture gates intact.
