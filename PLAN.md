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
