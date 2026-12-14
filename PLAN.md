# Plan — Phase 3 (Spark, Solder, Fume) & Phase 4 (Nozzle, Blue flame)

## Goal

Ship Blowtorch v0.5.0: capped in-page JavaScript (`spark`), deterministic offline
bundles (`solder`), residue clearing (`fume`), persistent/blue-flame identities
(`nozzle`), nozzle export/import, and cookie/storage/header diagnostics.

## What exists (v0.3 baseline)

- `BlowtorchProtocol` — `JSONValue`, `Wire`, `NDJSON`, `TorchConfig` (already has
  `default_nozzle`), `BlowtorchPaths` (no nozzle/bundle/ash dirs).
- `BlowtorchCore` — daemon dispatch, `TorchSession`, `SessionManager`,
  `PageConfiguration` (single default/private store), `EmberStore`, beam layer.
- `bt` — command table, parser, client, human renderer.
- Tests — protocol, beam/ember, config/paths, CLI. No live WebKit tests.

## Inferred intent

`default_nozzle` in `TorchConfig` and `privateBrowsing` in `TorchSession` are the
seams Phase 4 fills. `TorchLog` is the write-once diagnostic log; Spark's Ash
requirement means a minimal append-only audit file now, extended by Phase 5.

## Work breakdown

### Protocol layer

- [x] `BlowtorchPaths`: add `nozzles/`, `bundles/`, `keys/`, `ash.jsonl`; create dirs.
      check: `PathTests` covers new paths.
- [x] `Wire`: version `0.5.0`; add `scriptError`, `nozzleNotFound`, `archiveInvalid`
      codes with exit-code mapping.
      check: `WireTests` maps new codes.

### Core layer

- [x] `Nozzle/NozzleStore.swift` — `NozzleIdentity` + list/load/create/remove; default and
      `none` synthetic; UUID identifier for `WKWebsiteDataStore(forIdentifier:)`.
- [x] `Daemon/AshLog.swift` — append-only `ash.jsonl` writer for spark events.
- [x] `Solder/Solder.swift` — pure deterministic builder: inline CSS/fonts/images/scripts,
      sorted manifest with SHA-256 per asset, injected async fetcher.
- [x] `Session/TorchSession.swift` — nozzle/blue stores, custom UA, request/response
      header capture, `spark`, cookie/storage helpers, document HTML.
- [x] `Session/SessionManager.swift` — nozzle/blue through ignite; lookup by nozzle.
- [x] `Engine/PageConfiguration.swift` — per-nozzle data store; fresh non-persistent store
      for `none`/blue.
- [x] `Ember/EmberStore.swift` — optional nozzle tag on entries for scoped fume.

### Daemon layer (`Daemon.swift`)

- [x] `ignite` resolves nozzle/blue; `ps` reports them.
- [x] `spark`, `solder`, `fume` verbs.
- [x] `cookies`, `storage`, `headers` verbs (headers redact unless revealed).
- [x] `nozzle`, `export-nozzle`, `import-nozzle` verbs.

### CLI layer

- [x] `CommandTable` specs + flags + `eval` alias for `spark`.
- [x] `CLI.makeRequest` mappings; thread stdout TTY for ready `--reveal`.
- [x] Human renderers for new responses; completions words.

### Tests & docs

- [x] Core: NozzleStore, Solder determinism/manifest, AshLog append.
- [x] CLI: new specs registered, flags parse, help/completions include them.
- [x] Protocol: paths/exit codes.
- [x] README status/commands/directories; ROADMAP phase status; tick this plan.

## Validation

- `swift build` — passed.
- `swift test` — passed: BlowtorchProtocol 13, BlowtorchCore 29, BTCli 12;
  0 failures.
- Live daemon smoke (`spark`, `headers`, `cookies` set/list/delete, `storage`
  set/list/get/delete, `solder`, `nozzle` create/list, export/import, `fume --dry`,
  `snuff`) — passed against example.com.
- `cargo test` was not run: the offline sandbox has no cached crates and the Rust
  compiler was untouched.

## Risks / open questions

- WebKit exposes no public per-view proxy/extra-header API. Nozzles persist and
  apply user-agent fully; proxy/headers are stored and used for solder's asset
  fetches; document navigation headers remain WebKit's. Documented.
- Spark wall-clock is enforced by racing evaluation; JavaScript already running in a
  page cannot be preempted. CPU capping is best-effort, as noted in the roadmap.
- Solder inlining depends on CORS/allowed fetches; assets that fail stay external and
  are recorded as `external`/`failed` in the manifest.
- Blue-flame/quench interplay lands in Phase 6; sessions carry the `blue` flag now.

---

# Plan — Finish Phase 1 (Beam) & Phase 2 (Pilot light/Ember)

## Goal

Complete Blowtorch v0.3.0: the Beam agent surface (read/outline/find/actions/
navigation/look) and the Pilot light + Ember cache (damper/ember/preheat),
building on the partial code Cursor left uncommitted.

## What exists

Committed (v0.1, Phase 0):

- SwiftPM package, `blowtorchd` daemon, `bt` CLI, NDJSON socket, session
  lifecycle (`ignite`, `snuff`, `ps`), `assay`, `calibrate`, `tune`.
- `TorchSession` off-screen `WKWebView`; `SessionManager`; `NavigationPreheat`
  (DNS only); `ContentRuleStore`; `ConfigStore`.

Uncommitted (Cursor, mid-Phase 1/2):

- `Sources/BlowtorchCore/Beam/BeamDocument.swift` — `RawNode`, `BeamBlock`,
  `BeamDocument.assemble`, windows, outline filter, find, stable `bN` ids.
- `Sources/BlowtorchCore/Beam/BeamExtractor.swift` — DOM walk JS + extract API.
- `Sources/BlowtorchCore/Beam/PageScript.swift` — click/fill/select/press JS.
- `BlowtorchPaths` — `emberDirectory`, `looksDirectory`.
- `TorchConfig` — `ember_max_bytes`, `ember_max_count`, `read_max_blocks`.
- `Wire` — `blockNotFound` error; version `0.3.0`.
- `Package.swift` — links `Network`.

## Inferred intent

The Beam model/extractor/scripts and the ember/looks paths + config keys existed
but nothing consumed them. Cursor was building the engine layer first. To reach
v0.3.0 the missing work was the transport and surface: daemon verbs, CLI verbs,
ember store, damper, look, and tests/docs. No protocol shape changes beyond the
already-added `blockNotFound`.

## Work breakdown

- [x] **1. Ember store** — `Sources/BlowtorchCore/Ember/EmberStore.swift`
      - `.json` entry per URL hash: `{url, content_hash, stored_at, html, blocks}`.
      - store / lookup / list / drop / dropAll; prune oldest-first by count and bytes.
      - ember-limit config applied by daemon each request.
      - check: unit tests cover store, lookup, eviction, drop.

- [x] **2. TorchSession agent API** — `Sources/BlowtorchCore/Session/TorchSession.swift`
      - `extractBeam()` (walk + stamp `data-bt-block`).
      - `performClick/Fill/Select/Press` returning result + url/title/navigated.
      - `upload(block, files)` via `WKUIDelegate.runOpenPanelWith`.
      - `navigate(back/forward/reload/goto)` + `settle()`.
      - snapshot for `look`.

- [x] **3. SessionManager accessor** — `session(id:)`, `allSessions`.

- [x] **4. Daemon verbs** — `Sources/BlowtorchCore/Daemon/Daemon.swift`
      - `read`, `outline`, `find`, `click`, `fill`, `press`, `wait-for`,
        `select`, `upload`, `back`, `forward`, `reload`, `goto`, `look`,
        `damper`, `ember`, `preheat`.
      - read: cursor/truncated schema; URL→ember hit skips network.

- [x] **5. CLI surface** — `CommandTable.swift`, `CLI.swift`
      - specs/flags (`--regex`, `--cursor`, `--max`, `--full`, `--on`,
        `--set`, `--refresh`), request mapping, format-aware output
        (text/markdown/outline), human rendering.

- [x] **6. Tests** — Beam window/find/outline, ember store, config keys, CLI flags,
      new error exit code.

- [x] **7. Docs** — README status/commands/config; ROADMAP phase status.

## Validation

- `swift build` — passed.
- `swift test` (Xcode toolchain for XCTest) — passed:
  - BlowtorchCoreTests: 22 tests, 0 failures.
  - BTCliTests: 10 tests, 0 failures.
  - BlowtorchProtocolTests: 4 tests, 0 failures.
- End-to-end against the bundled daemon (example.com):
  `ignite`, `read` (network + ember hit), `outline`, `find`, `click`, `fill`
  (not-field→exit 1), `press`, `select` (not-select→exit 1), `upload`
  (not-file→exit 1), `back`, `forward`, `reload`, `goto`, `wait-for`, `look`
  (PNG), `preheat`, `ember list/drop`, `damper`, `snuff`, `down` — all as expected.

## Risks / open questions

- File uploads rely on `WKUIDelegate.runOpenPanelWith`; documented as the
  programmatic equivalent of a user selection.
- Ember is keyed by URL; freshness is best-effort until Flicker/ETag (Phase 5).
  `--refresh` forces network.
- Phase 2's `@preheat` manifest is a Phase 7 script feature; the primitive is
  exposed as `bt preheat <url>` now.
- Block ids are stamped by the latest read/outline/find/wait-for; re-read after
  a navigation before addressing blocks.

---

# Plan — Phases 5–8 (Flicker/Ash, Temper/Quench/Refractory, Torchlight, v1.0)

## Goal

Ship Blowtorch v1.0: change detection (`flicker`), a full audit trail
(`ash tail|stats|replay`), resource governors (`temper`, `quench`, `thaw`,
`refractory`, `gauge`, `flue`, `fetch`), observability (`flame`, `watch`), the
`.btl` batch runner (`run`), and the agent surface (`mcp`, SDKs, frozen contract).

## What exists

Phase 4 baseline is uncommitted but green: build passes, `swift test` = Core 29,
BTCli 12, Protocol 13. `AshLog` writes sparks; `NavigationTiming` has dns/connect/
tls/ttfb/text (dns/connect/tls always 0); `TorchSession` captures response headers;
`SessionManager` owns sessions; `Daemon` dispatches verbs; `bt` has a command table.

## Inferred intent / constraints

WebKit exposes no public per-request interceptor or arbitrary navigation-header
API. Flue therefore implements `--block` (real content-rule list), `--mock` for the
main document, and `--header` for daemon-side fetches only; this is documented as
best effort. Per-session RSS/CPU cannot be isolated from WebKit child processes,
so temper checks process-wide metrics at command boundaries (best effort).

## Work breakdown

### Protocol
- [x] `Wire`: add `downloadDenied`, `robotsDisallowed`, `queueFull`, `quenchInvalid`
      codes mapped to existing exit codes; bump version to 1.0.0 at close-out.
- [x] `BlowtorchPaths`: add `quenchedDirectory`, `downloadsDirectory`.
- [x] `TorchConfig`: add `temper_rss_bytes`, `temper_cpu_percent`, `temper_wall_seconds`,
      `max_concurrency`, `host_rate_ms`, `respect_robots`, `download_allow`.
- [x] `Script`: pure `.btl` line parser (directives + verbs + quoting).

### Core
- [x] `Flicker/Flicker.swift`: token/word diff over `BeamBlock`s, pure.
- [x] `Ash/AshReader.swift`: read events, per-session replay plan, stats aggregation.
- [x] `Temper/Temper.swift`: ceilings + `ResourceProbe` (RSS/CPU/wall check).
- [x] `Temper/QuenchStore.swift`: JSON session snapshots under `quenched/`.
- [x] `Refractory/Robots.swift`: robots.txt parser + per-host cache.
- [x] `Refractory/Refractory.swift`: request queue actor + per-host rate limiter +
      download deny policy (pure).
- [x] `Flue/Flue.swift`: block-rule JSON builder + mock resolution.
- [x] `Timing/TimingProbe.swift`: URLSessionTaskMetrics DNS/connect/TLS/TTFB probe
      and `FlameTiming` phase shape.
- [x] `Session/TorchSession.swift`: temper ceilings, validators, history, last beam,
      quench capture/restore, flue block/mock, download policy hooks.
- [x] `Daemon/Daemon.swift`: `flicker`, `ash`, `temper` flags, `quench`, `thaw`,
      `gauge`, `fetch`, `flame`, `ash replay`, refractory wiring, flue wiring.

### CLI
- [x] `CommandTable`: specs + flags for every new verb.
- [x] `CLI.makeRequest` mappings; special-case `watch`, `ash tail|stats`, `mcp`, `run`.
- [x] `MCP.swift`: JSON-RPC stdio handler exposing ignite/beam/click/flicker/snuff.
- [x] `ScriptRunner.swift`: execute `.btl`, NDJSON per line, line-number failures.
- [x] `Watch.swift`: poll `read` and render a read-only terminal beam.
- [x] `Completions`: add new verbs/flags.

### Tests
- [x] Flicker diff (add/remove/change), Ash stats + replay plan, robots parser,
      download deny, temper check, quench round-trip, script parser, flame shape,
      MCP handler. Update CLI docs tests for new verbs.

### Docs
- [x] README status/commands/config/paths; ROADMAP phase status; new SDKs.
- [x] Phase 8: version 1.0.0, contract note, cask template; signing deferred.

## Validation

- `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build --disable-sandbox`
- `DEVELOPER_DIR=… swift test --disable-sandbox` (all suites green)
- Git history/status reviewed; no credentials touched.

## Risks

- WebKit cannot intercept sub-resource requests; Flue `--mock` is main-document only
  and `--header` is limited to daemon-side fetches. Temper is process-wide.
- Distribution/notarization needs credentials; only the cask template and docs ship.

## Validation (Phase 5–8)

- `swift build --disable-sandbox` — passed.
- `swift test --disable-sandbox` — passed: Protocol 18, Core 53, BTCli 20;
  0 failures.
- Offline daemon smoke (`up`, `gauge`, `quench list`, `ash stats`, `assay`,
  `ash replay` not-found, `down`) — passed.
- Live WebKit smoke against example.com (`ignite`, `read`, `flame`, `flicker`
  with conditional 304, `quench`, `quench list`, `thaw`, `ash tail`, `ash replay
  --dry`, `ash replay`, `fetch`, `snuff`, `down`) — passed.
- `cargo test` not run: the Rust compiler was untouched.

---

# Plan — MCP browser actions and visual fallback (2026-12-13)

## Goal

Expose the existing browser-reading, interaction, and navigation verbs through
`bt mcp`, and return `look` screenshots as native MCP image content.

## What exists

- The working tree is clean; recent commits shipped the v1.0 agent surface.
- `Sources/bt/MCP.swift` exposes only `ignite`, `beam`, `click`, `flicker`, and
  `snuff`, returning daemon responses as text.
- The daemon already implements `outline`, `find`, `fill`, `press`, `select`,
  `wait-for`, `back`, `forward`, `reload`, `goto`, and `look`.
- `look` writes a PNG beneath `BlowtorchPaths.looksDirectory` and returns its
  path and dimensions; the MCP bridge currently does not load or embed it.
- `Tests/BTCliTests/CLITests.swift` contains focused MCP contract tests.

## Inferred intent

Complete the agent-facing browser workflow without duplicating browser logic:
MCP tools should map to existing daemon verbs and preserve their wire responses.
For visual fallback, retain the CLI's secure PNG-on-disk behavior while embedding
that generated PNG as a standard MCP image content item.

## Work breakdown

- [x] Expand MCP tool schemas and request mappings for outline/find/fill/press/
      select/wait-for/navigation and look; keep file upload and arbitrary JS out
      of MCP to avoid granting implicit local-file or script execution.
      - files: `Sources/bt/MCP.swift`
      - check: tool listing and mapping tests cover every exposed verb/options.
- [x] Return look output as text metadata plus native `image` content, loading
      only PNGs directly inside the configured looks directory.
      - files: `Sources/bt/MCP.swift`
      - check: screenshot response includes PNG bytes and rejects paths outside
        the looks directory.
- [x] Update MCP tests and user-facing documentation.
      - files: `Tests/BTCliTests/CLITests.swift`, `README.md`
      - check: focused MCP tests and README describe the complete surface.

## Validation

- `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter MCPTests`
  — passed, 7 tests.
- `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build` — passed.
- `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test` — passed.

## Risks / open questions

- MCP consumers may differ in image support; use the standard MCP
  `content: [{type: "image", data, mimeType}]` shape and retain text metadata.
- Upload and arbitrary JavaScript remain available only through the existing
  CLI, not newly exposed as MCP tools.

## Status

All Phase 5–8 work is implemented and reachable from a public entry point. The
only deferred item is signing/notarization (no Developer ID credentials); the
templated packaging scripts and the Homebrew cask are in `scripts/`.

---

# Plan — Final stabilization (2026-12-14)

## Goal

Restore required CI, report memory measurements without suppressing observed values, and fix only demonstrated lifecycle or resource-retention defects.

## What exists

- The worktree was clean at `6b8bef0`; latest commits are `6b8bef0` and `14a389f`.
- Both latest CI runs fail in `swift build` while type-checking the long expression in `BeamDocument.semanticHash` at `Sources/BlowtorchCore/Beam/BeamDocument.swift:420–421`; neither reaches tests or Rust.
- At baseline, `SystemMetrics.residentBytes()` returned `0` on failure and
  `SnuffMemory.sample()` kept the lower sample and clamped final RSS; both were
  corrected below.
- `PageConfiguration` lazily creates the shared process pool when a session is
  configured; daemon startup now also defers `ContentRuleStore.shared`.
- Baseline README memory claims and test totals were stale; they now report the
  release profile, its limitations, and the final verified suite totals.

## Inferred intent

Fix the deterministic Swift compiler failure without reducing coverage; make teardown measurements preserve actual immediate and stabilized readings and expose unavailable samples; investigate daemon startup and session teardown before optimizing WebKit ownership; update claims only with measurements actually collected.

## Work breakdown

- [x] Restore the local Swift CI build — split the complex semantic-hash expression
      into typed components without changing its hash input or separators.
      - files: `Sources/BlowtorchCore/Beam/BeamDocument.swift`,
        `Tests/BlowtorchCoreTests/BeamTests.swift`
      - check: Xcode debug/release builds and focused semantic-hash test pass.
- [x] Correct memory sampling — represent failed/invalid reads as unavailable,
      preserve before/immediate/stabilized measurements and signed deltas, and test
      increasing, decreasing, missing, and invalid RSS values.
      - files: `SystemMetrics.swift`, `SessionManager.swift`, callers/rendering,
        memory sampling tests
      - check: regression tests pass; no low-water selection or zero fallback.
- [x] Audit memory attribution and lifecycle — separate daemon RSS from physical
      footprint, report WebKit/session attribution as unavailable, defer
      `ContentRuleStore` initialization, and exercise repeated mocked-session teardown.
      - files: daemon/session metrics and lifecycle sources and tests
      - check: local lifecycle profile recorded with attribution limits; 20 MB target
        remains unmet and is not represented as achieved.
- [x] Run supported package and SDK checks — Swift, Rust, Python package validation,
      TypeScript build, and packaging preflight.
      - files: CI workflow and SDK metadata/lockfile
      - check: results recorded below; signing/notarization not attempted.
- [x] Correct stabilization documentation — update test totals and memory/CI claims
      to match verified evidence.
      - files: `README.md`, `ROADMAP.md`
      - check: figures state build type, environment, scope, and attribution limits.
- [ ] Verify hosted CI on the final revision — unavailable until the branch is pushed.
      - files: none
      - check: required GitHub Actions jobs run on the final commit; pushing is not
        authorized by the user.
- [x] Final verification — re-run the final local checks, review diff/status, and
      remove only generated artifacts from this work.
      - files: all changed files
      - check: local checks pass; no commit, push, or publication.

## Validation

- `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build` — passed.
- `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test` — passed:
  Protocol 26, Core 122, BTCli 43; 191 total, 0 failures.
- `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter BeamDocumentTests`
  — passed, 9 tests, including the semantic-hash regression.
- `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter DocumentationTests`
  — passed, 4 tests.
- `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release`
  — passed; release daemon binary 3,139,624 bytes, CLI binary 902,736 bytes.
- `cargo test --locked --manifest-path rust/Cargo.toml` — passed, 41 tests.
- `python3 -m compileall -q sdks/python/blowtorch` — passed.
- Python wheel build — passed in a temporary venv after the global Python environment
  was found to lack setuptools; CI explicitly installs setuptools.
- `npm --prefix sdks/typescript ci --ignore-scripts` and `npm --prefix sdks/typescript run build` — passed.
- No standalone Python or TypeScript SDK unit-test script exists; CI runs the
  available Python compile/wheel checks and TypeScript build.
- `bash -n` on packaging/maintenance scripts — passed; signing/notarization not attempted.
- Local mock-page release profile — fresh idle across runs 57.52–57.69 MiB RSS /
  8.50–8.69 MiB footprint; initial idle 57.62–57.94 MiB / 8.58–8.91 MiB.
  Final run: one session 86.75 MiB / 20.99 MiB; three sessions
  88.06 MiB / 21.38 MiB; after snuff all 88.08 MiB / 21.25 MiB, with 87.91 MiB /
  21.06 MiB after 10 seconds. Both RSS and footprint stabilization status were
  stable; WebKit child attribution unavailable. Two other runs showed one-session
  RSS/footprint ranges of 86.50–107.41 / 20.78–41.81 MiB.
- Idle `vmmap` snapshot — 8.66 MiB physical footprint; resident mappings include
  JavaScriptCore 29.4 MiB, WebKit 18.1 MiB, and WebCore 43.2 MiB. Shared pages
  overlap and must not be added as unique physical memory.
- Release checks — `blowtorchd` 3,139,624 bytes; first mock navigation to text
  286 ms; five warm calibration round-trips 1–2 ms, with one first-command
  sample at 168 ms; absent-daemon first-command samples 120–810 ms.
- CI daemon smoke command (`bt assay`, then `bt down`) — passed; socket 0600,
  configuration valid, blocklist ready, WebKit detected.
- `git diff --check` — passed; generated node modules, Python build metadata,
  bytecode, and profiling fixtures removed. `package-lock.json` retained for CI.
- Latest known hosted Actions failures were on the pre-fix revision at `swift build`;
  final branch status must be refreshed after an authorized push.

## Risks / open questions

- The local default developer directory is Command Line Tools, which cannot resolve XCTest; Xcode is installed and will be selected explicitly for Swift tests.
- macOS WebKit child-process attribution and shared-memory accounting may not be reliable from the daemon; report missing/ambiguous attribution rather than infer zero or sum RSS as physical memory.
- The 20 MB idle RSS objective remains unmet. The current profile does not separate
  application-controlled overhead from mapped framework memory.
- A GitHub Actions run for this branch requires a push, which is not authorized;
  local green checks cannot establish remote CI success.

## Final stabilization progress (2026-12-14)

- [x] Correct the Swift 6.3 compiler failure — split `Flicker.signature` into
      explicitly typed intermediate values and a `parts` array.
      - files: `Sources/BlowtorchCore/Flicker/Flicker.swift`
      - check: focused `FlickerTests` passes and the full Swift suite passes locally.
- [x] Add a signature-state regression
      - files: `Tests/BlowtorchCoreTests/Phase5Tests.swift`
      - check: required, disabled, checked, selected, expanded, pressed, and validity
        changes remain change-detected.
- [x] Strengthen CI diagnostics and packaging coverage
      - files: `.github/workflows/ci.yml`
      - check: workflow now prints macOS/Xcode/SDK/toolchain versions and syntax-checks
        packaging scripts. Swift, SDK, Rust, smoke, and build steps remain separate.
- [x] Complete local component validation
      - Swift build and 192 Swift tests pass locally: Protocol 26, Core 123, CLI 43.
      - Rust: 41 tests pass.
      - Python SDK: compile and isolated wheel build pass.
      - TypeScript SDK: `npm ci` and `tsc` build pass.
      - Bundle packaging: ad-hoc `.app` and CLI bundle build pass.
- [x] Complete repeated cold-start memory trials
      - files: `README.md`
      - check: fresh mean 57.67 MiB RSS / 8.67 MiB footprint; one-session mean
        86.91 MiB / 20.50 MiB; two-second post-`snuff --all` mean
        88.21 MiB / 20.80 MiB. The 20 MiB target remains unmet.
- [x] Hosted CI on the pushed stabilization SHA
      - check: commit `eeefcdc475a0a907c70df35ed3a93be828e84189` completed
        GitHub Actions run 49206725808 successfully:
        https://github.com/XenoChrome370/Blowtorch/actions/runs/49206725808

---

# Plan — Complete final CI and memory stabilization (2026-12-14)

## Goal

Fix the hosted CI failure, prove the pushed revision is green, classify post-session
memory retention without overstating it, and document reproducible measurements.

## What exists

- Committed baseline: `273c984` merges stabilization commit `cbeb49d`.
- Hosted run `49205295786` fails in the `Swift build` step on macOS 26 / Swift 6.3.3.
- The exact compiler failure is in `Flicker.signature`: the optional- and
  interpolation-heavy array expression at `Sources/BlowtorchCore/Flicker/Flicker.swift:86`
  exceeds Swift 6.3.3's type-checking budget.
- Local environment currently reports macOS 27.2.1 and Swift 6.4.2 with the Command
  Line Tools default; the repository also has Xcode for selected test builds.
- Existing post-session measurements are process-wide: RSS and physical footprint
  remain elevated after `snuff --all`, but no session-attributed leak measurement is
  established.
- Session teardown, idle-damper, and memory-sampling code already exists and is
  covered by tests.

## Inferred intent

The hosted failure is deterministic source/type-checker behavior, not a runner
dependency or missing framework. Split the Flicker signature construction into
explicitly typed string components and retain the exact same token separators and
optional-state encoding. Add a regression test that constructs all BeamBlock optional
fields and verifies stable signatures. Then review the complete workflow and all
other CI/packaging surfaces, push only after local verification, and wait for hosted
CI on the actual pushed SHA.

## Work breakdown

- [x] Fix Swift 6.3 type-checking failure
      - files: `Sources/BlowtorchCore/Flicker/Flicker.swift`,
        `Tests/BlowtorchCoreTests/Phase5Tests.swift`
      - check: clean debug build passes with a Swift 6.3-compatible expression shape
        and signature content is unchanged.
- [x] Run Swift and lifecycle verification
      - files: `Sources/BlowtorchCore/**`, `Tests/**`
      - check: all Swift build/tests pass; snuff lifecycle and memory regressions pass.
- [x] Audit and run Rust/Python/TypeScript/packaging checks
      - files: `.github/workflows/ci.yml`, `rust/**`, `sdks/**`, `scripts/**`
      - check: cargo tests, Python compile/wheel, TypeScript build, shell syntax,
        and bundle/package preflight pass or required credentials are explicitly deferred.
- [x] Complete memory investigation
      - files: lifecycle and metrics sources/tests; `README.md`; `PLAN.md`
      - check: multiple cold trials distinguish RSS, footprint, retained mappings,
        reclaim timing, and framework/system/cache attribution; no cache purge used.
- [x] Update reproducible documentation
      - files: `README.md`, `PLAN.md`
      - check: unmet targets remain unmet; hosted run URL and pushed SHA are recorded
        only after success.
- [x] Verify hosted CI on final merged revision
      - files: git only
      - check: GitHub Actions run associated with the final pushed commit is green.

## Source-level memory follow-up (2026-12-14)

- [x] Replace the `spark()` timeout with an exactly-once race that cancels the losing
      evaluation/timeout task and clears pending races during session teardown.
- [x] Test normal Spark completion, timeout, cancellation, teardown, and 20 repeated calls.
- [x] Repeat create/navigate/destroy cycles 1, 5, 10, and 20 times on one daemon:
      RSS plateaus around 87.81–88.34 MiB and footprint around 21.28–21.44 MiB after
      the first session, with zero sessions at every recorded cycle.
- [ ] Hosted CI rerun for the source-level optimization commit.

## Validation

- `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build`
- `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test`
- `cargo test --locked --manifest-path rust/Cargo.toml`
- `python3 -m compileall -q sdks/python/blowtorch`
- Python SDK wheel build in an isolated environment
- `npm ci --ignore-scripts --prefix sdks/typescript`
- `npm --prefix sdks/typescript run build`
- `bash -n scripts/*.sh`
- Packaging/bundle preflight for existing scripts
- Clean-checkout Swift build reproduction
- Multiple cold-start daemon memory trials plus `snuff --all` and extended idle samples

## Risks / open questions

- Hosted Swift/Xcode/SDK versions must be recorded from the complete run log, not
  inferred from `macos-latest`.
- The local Swift 6.4 compiler may not reproduce the Swift 6.3 type-check failure;
  the source fix must remove the expensive expression independently of a local repro.
- RSS and physical footprint are process-wide under macOS and do not prove a leak or
  a session-attributed allocation.
- Elevated resident framework mappings may be reclaimable, cached, shared, or
  framework-owned; `vmmap` and teardown timing must not be interpreted as purgeable
  application memory.
