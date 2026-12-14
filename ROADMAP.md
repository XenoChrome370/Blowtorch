# Blowtorch — Roadmap

> A headless-first, very lightweight browser that agents drive from a CLI.

Blowtorch takes the WebKit engine work from Dormouse (pre-resolved hosts, content-rule
blocking, session snapshots, dormant pages) and drops the part a machine does not need:
the window. What remains is a small resident process that renders pages off-screen and a
thin CLI that any agent can shell out to.

The name is the design brief. A blowtorch is a *tool*, not a room: it is pointed at one
thing, it is hot, it is small enough to hold, and it is switched off the moment the work is
done. Every feature below is named after the torch it belongs to.

---

## Design constraints

These are load-bearing. A proposal that violates one gets rejected, not scheduled.

| Constraint | Budget | Why |
|---|---|---|
| Idle daemon RSS | **≤ 20 MB** with a pilot light, 0 MB asleep | A browser an agent leaves running all day must cost less than the agent's own context window |
| Resident binary size | **≤ 8 MB** on disk | `brew install` must feel like installing `jq`, not installing Chrome |
| Cold command latency | **≤ 120 ms** (`bt ps` with the daemon asleep) | Agents poll. A 400 ms poll tax adds up over a hundred calls |
| Warm page open | **≤ 400 ms** to first text block | Text-first means the agent gets something useful before the page is finished |
| Runtime dependency | **Apple WebKit only** | No Chromium, no Node, no bundled browser. System framework, public API |
| Network behaviour | denies by default | No telemetry, no update pings, no phone-home. Local socket only, `chmod 600` |
| Determinism | same input → same output shape | Agents parse this. Field names, ordering and exit codes are a contract |

**Non-goals.** No visible GUI (a later `torchlight` terminal viewer is the ceiling), no
extensions, no DRM playback, no full Chrome DevTools Protocol emulation, no video capture,
no cloud service.

---

## Shape

```
blowtorchd        resident engine: one WebKit process pool, off-screen pages,
                  Unix domain socket ~/.blowtorch/run/torch.sock (0600)
bt                thin CLI client: parses argv, writes one request, prints NDJSON
```

`blowtorchd` is an accessory-policy app bundle (no Dock icon, `LSUIElement`), so WebKit has
the AppKit run loop it expects while nothing is ever shown on screen. Pages live in
off-screen windows; nothing is composited to a display. The CLI talks to the daemon over
the socket and never links WebKit, which is why `bt` starts in single-digit milliseconds.

If the daemon is not running, `bt` starts it, does the work, and leaves it asleep — the
agent never learns whether a pilot light was lit.

```
bt ignite https://example.com --json
bt read 4f2a --format markdown
bt click 4f2a b12
bt snuff 4f2a
```

One vocabulary, one verb per intent, `--json` everywhere, exit codes that mean something.

---

## Remake: the Xcode project is scaffolding, not the product

The fork point is an Xcode application. Blowtorch is two command-line executables and
no window, so the project format changes before the first feature is built. Xcode stays a
fine *editor* for a Swift package; it is not the build system, the test runner, or the
distribution format.

The remake is a phase, not an afternoon: the engine files move, the GUI is deleted, and
the tests, CI, and packaging scripts are rewritten against the package. The order below
keeps the tree buildable at every step.

### Repository after the remake

```
Package.swift
Sources/
  BlowtorchProtocol/    shared request/response types + NDJSON codec (no WebKit)
  BlowtorchCore/        off-screen WKWebView host, blocklist, preheat, beam extraction
  blowtorchd/           resident daemon executable
  bt/                   CLI executable (never links WebKit)
Tests/
  BlowtorchProtocolTests/
  BlowtorchCoreTests/
  BTCliTests/
rust/                   blocklist compiler (build-time only)
scripts/                bundle, sign, notarize, blocklist refresh
```

### Delete list

- `Blowtorch.xcodeproj/` and `project.yml` — replaced by `Package.swift` plus a small
  `scripts/bundle-daemon.sh` that wraps the daemon binary in the accessory `.app` WebKit
  expects.
- `Blowtorch/App/`, `Blowtorch/Browser/`, `Blowtorch/Chrome/` — SwiftUI chrome, tab bar,
  omnibox, bookmarks, downloads UI, settings. A machine has none of these.
- `Blowtorch/AppIcon.icon/`, `Blowtorch/Assets.xcassets/`, `Blowtorch/Resources/StartPage/`.
- `BlowtorchTests/` — rewrite the surviving persistence tests against the package and
  delete the ones that only exercise view state.
- `scripts/package.sh`, `scripts/notarize.sh` — the Xcode archive/DMG flow; replaced by a
  universal-binary build and a notarized archive.
- The `xcodebuild` and `xcodegen` steps in `.github/workflows/ci.yml`.
- `Blowtorch/Info.plist` and the entitlements, unless the bundled daemon still needs them.

### Keep list

- `Blowtorch/Engine/PageConfiguration.swift`, `ContentRuleStore.swift`, and
  `NavigationPreheat.swift` → moved into `Sources/BlowtorchCore/` and de-GUI'd.
- `Blowtorch/Resources/Blocker/blocker.deflate` → a bundled resource of `BlowtorchCore`.
- `rust/` unchanged.
- The last GUI build at tag `dormouse-1.4.5`, for reference only. It is not carried in
  `main` after the remake.

Deleting the project is not a loss: Xcode opens `Package.swift` directly, so breakpoints
and the debugger still work. What disappears is the app target, the scheme, the xcodegen
step, and the assumption that the product is something a person launches.

### Order of work

1. Add `Package.swift` with the four targets and move the three engine files. Make
   `swift build` green before touching anything else.
2. Port the persistence tests that survive; delete the GUI-only tests.
3. Delete GUI sources and resources that no executable references.
4. Delete `Blowtorch.xcodeproj` and `project.yml`; keep nothing generated by Xcode.
5. Rewrite CI: `swift build`, `swift test`, `cargo test`; drop xcodegen and the
   version-survives-generation check.
6. Replace the Xcode packaging scripts with a universal-binary build, bundle the daemon,
   sign it, and notarize the archive.

---

## Feature set

### Phase 0 — Strike (v0.1)

> **Status: complete.** Shipped on 2026-12-12. The remake, daemon, CLI, session
> lifecycle, health/calibration verbs, completions, config hot reload, and idle watchdog
> are implemented and covered by Swift and Rust tests. Phase 1 (Beam) is next.

The torch strikes and holds a flame. The first release is the remake plus the smallest
daemon that can be talked to.

- **Forge** — the repository remake above: SwiftPM package, `blowtorchd` and `bt`
  executables, engine moved, Xcode project deleted. `swift build -c release` is the only
  build step.
- **Strike** — `blowtorchd` accessory app bundle + `bt` client, Unix socket,
  newline-delimited JSON request/response, 0600 socket, per-uid lockout.
- **Ignite** / **Snuff** — session lifecycle. `bt ignite <url>` returns a session id, title,
  final URL, status code and a coarse phase timing, plus the beam's `total_blocks`,
  `truncated`, and `source` (`network` for a fetch, `mock` for `--mock`). `bt snuff <id>`
  tears the session down and reports daemon RSS and physical-footprint samples before,
  immediately after, and after a stabilization window, along with signed changes and
  `pages_surviving`. These process-wide samples do not establish session-attributed
  reclamation.
- **Sessions list** — `bt ps` prints live sessions, age, and last action. Per-session
  RSS and physical footprint are unavailable because WebKit work is not attributable
  to individual sessions.
- **Daemon control** — `bt up`, `bt down`, `bt restart`, `bt ping`, and `bt logs
  [--follow]`. The CLI still auto-starts the daemon, but an agent running a fleet wants
  to own the lifecycle explicitly.
- **Assay** — `bt assay` is the one-screen health report: daemon state and uptime, socket
  path and permissions, WebKit version, blocklist cache hit or miss, config path, residual
  sessions, and the last ten errors. It exits non-zero when a load-bearing check fails, so
  it doubles as the CI smoke test.
- **Tune** — `bt tune get/set/list/reset` over `~/.blowtorch/config.json`: default format,
  default nozzle, damper window, RSS ceiling, and per-verb defaults. The daemon reads it
  once and hot-reloads on write; the CLI reports the effective value, never a guess.
- **Completions and help** — `bt completions bash|zsh|fish` generated from the same
  command table as `bt help` and the man page. `bt help <verb>` prints flags, exit codes,
  and one example. Help works offline, without a daemon.
- **Calibrate** — `bt calibrate` measures the constraint table (idle RSS, resident size,
  cold `bt assay` latency, warm open) and prints pass/fail per budget. This is the check
  that keeps the rest of the roadmap honest.
- Idle watchdog: no requests for 10 minutes → sessions quench and the daemon exits.
- The engine modules from Dormouse, moved into `BlowtorchCore` and stripped of every
  reference to a window, a display, or a preference pane.

### Phase 1 — Beam (v0.2)

> **Status: complete.** `read`, `outline`, `find`, `click`, `fill`, `press`,
> `wait-for`, `select`, `upload`, `back`, `forward`, `reload`, `goto`, and `look`
> are implemented in the daemon and CLI. Blocks carry stable ids and every
> response carries the truncation schema.

**The beam** is the light the torch throws on the page: what the agent actually sees. This
phase decides whether Blowtorch is usable, so it gets built before anything clever.

- **Beam** — the page rendered as readable text, not pixels: readability extraction →
  markdown with stable **block ids** (`b12`, `b13`) that survive re-reads of the same page
  version. Agents address elements by block id instead of guessing selectors from prose.
- **Outline** — `bt outline <id>` prints the heading tree plus interactive elements
  (links, inputs, buttons) as a flat list with ids, one line each. Cheap to read, cheap to
  grep.
- **Sightless by default** — the accessibility tree is the primary interface. Screenshots
  are opt-in (`bt look`), because a PNG costs an agent thousands of tokens to look at.
  When a screenshot is requested it is written to a file and the path is printed, never
  inlined.
- Forms, links, and dialogs come out of the outline as first-class verbs: `bt fill`,
  `bt click`, `bt press`, `bt wait-for`.
- **Navigate** — `bt back`, `bt forward`, `bt reload`, and `bt goto <url>` move an existing
  session without a new ignite, so a script does not pay for a fresh session id.
- **Find** — `bt find <id> <text>` returns matching block ids plus a line of context.
  The default is a literal, case-insensitive match; `--regex` is opt-in.
- **Select and upload** — `bt select <id> b12 <option>` chooses a `<select>` value and
  `bt upload <id> b12 <path>...` attaches files to a file input. Both are outline verbs,
  addressed by block id like everything else.
- Truncation is a schema, not a surprise: every response carries `truncated`,
  `total_blocks`, and a resume cursor. `source` names where the beam came from:
  `network`, `ember` (a warm cache hit), or `mock` (a Flue fixture).

### Phase 2 — Pilot light and Ember (v0.3)

> **Status: complete.** Ember caches serialized DOM + extracted blocks by URL
> with count/byte eviction; `read` reports `"source": "ember"` on a hit and
> `--refresh` bypasses it. `damper` reports/sets the idle window, and `preheat`
> warms DNS. The script-level `@preheat` manifest lands with the Phase 7 runner.

- **Pilot light** — a resident-but-idle daemon holding one warm WebKit process pool, so
  the first command after an hour of silence still costs ~200 ms instead of ~1.5 s. The
  pilot light is a *state*, not a process, and the daemon drains to zero after its damper
  window.
- **Damper** — `bt damper` reports and sets the idle window, reports the configured RSS
  ceiling, and shows what would be dropped if it fired now.
- **Ember** — the warm page cache: serialized DOM + extracted text for recently read
  pages, keyed by URL and content hash. `bt read` on an ember hit skips the network
  entirely and says so in the response (`"source": "ember"`). `bt ember list`, `bt ember
  drop`. Bounded by count and by bytes, default 32 MB, evicting oldest-first.
- **Preheat** — declared in the manifest of a script (`@preheat next.html`). Blowtorch
  resolves DNS *and* opens TCP/TLS idle sockets ahead of the next navigation, continuing
  Dormouse's pre-resolution trick in a context where a human is not hovering a link.

### Phase 3 — Spark, Solder, Fume (v0.4)

> **Status: complete.** `spark` (alias `eval`) runs a capped expression with the
> no-net guard and appends to Ash; `solder` writes a deterministic bundle with a
> sorted SHA-256 manifest; `fume` previews and clears cookies, storage, cache, and
> ember per nozzle or profile.

- **Spark** — run one JavaScript expression in a live page and return the result as JSON.
  Wall-clock and CPU capped (default 250 ms), no network side effects unless
  `--allow-net`, and every spark is logged to **Ash** with its duration.
- **Solder** — weld a live page into a self-contained offline bundle: one HTML file with
  inlined CSS, fonts, and images, plus a `manifest.json` listing every asset and its hash.
  Deterministic output (sorted, normalized) so two runs of the same page diff to nothing.
- **Fume** — clear the residue: cookies, storage, cache, and ember entries for a nozzle or
  a whole profile, with a preview (`--dry`) that lists exactly what would be destroyed.

### Phase 4 — Nozzle, Blue flame (v0.5)

> **Status: complete.** Nozzles are directories keyed to per-identity WebKit data
> stores; `--nozzle none` and `--blue` use fresh in-memory stores. `export-nozzle`
> / `import-nozzle` sign an Ed25519 archive; `cookies`, `storage`, and `headers`
> expose and repair an identity, with sensitive headers redacted by default.

A torch with one nozzle does one job. An agent fleet needs several, cleanly.

- **Nozzle** — the identity a session burns through: cookie jar, `localStorage`,
  user-agent, proxy, and optional header set. `bt ignite --nozzle research` reuses that
  identity; `--nozzle none` is fresh every time. Nozzles are directories on disk, so they
  can be copied, archived, or thrown away.
- **Blue flame** — the hottest, cleanest burn: an in-memory-only nozzle where every write
  goes to a RAM disk namespace and nothing is ever persisted. For credential-adjacent
  work and anything that must leave no trace. A blue-flame session cannot be quenched —
  freezing it would defeat the point.
- **Nozzle handoff** — `bt export-nozzle` / `bt import-nozzle` as a single signed archive,
  so one machine can hand a logged-in identity to another without copying a profile dir.
- **Cookies and storage** — `bt cookies <id> list|get|set|delete` and `bt storage <id>
  list|get|set|delete` diagnose an identity without opening a devtools pane. Writes target
  the session's nozzle, so a script can repair a login it owns.
- **Headers** — `bt headers <id>` prints the request and response headers for the current
  document. `Authorization` and `Cookie` are redacted by default; `--reveal` shows them
  only when stdout is a TTY or `--yes` is passed.

### Phase 5 — Flicker and Ash (v0.6)

> **Status: complete.** `flicker` diffs beams at word-token granularity after a
> conditional ETag/Last-Modified pre-check; `ash tail|stats|replay` reads and
> replays the audit trail that now records navigations, actions, sparks, fetches,
> solder bundles, quench/thaw, and temper breaches.

This is where Blowtorch stops being a page-fetcher and becomes a *monitor* an agent can
trust to be quiet.

- **Flicker** — change detection. `bt flicker <id> [--since <hash>]` returns only the
  changed blocks since the last read, as a token-level diff (`+/-` lines with block ids,
  not a full page). A polling agent pays for the delta, not the page. Includes a cheap
  pre-check: `Last-Modified`, `ETag`, and a content hash, so an unchanged page costs one
  request and zero extraction.
- **Ash** — the audit trail of what the burn left behind: every navigation, request,
  blocked tracker, spark, click, and byte transferred, flushable to `ash.jsonl`.
  `bt ash tail --follow` for humans; `bt ash stats` for cost accounting (requests,
  bytes, blocked trackers, sparks run).
- **Ash replay** — `bt ash replay <session>` re-runs a session's action list against a
  fresh nozzle. Regressions become reproducible bug reports instead of anecdotes.

### Phase 6 — Temper, Quench, Refractory (v0.7)

> **Status: complete.** `--rss/--cpu/--wall` ceilings fail with exit 4; `quench`
> freezes a session to `quenched/` and `thaw` restores it; refractory adds a
> global queue, per-host spacing, `robots.txt`, and a download deny; `gauge`
> reports the thermal state; `flue` blocks sub-resources and mocks the main
> document; and `fetch` is the recorded download exception. RSS and CPU limits
> apply to the daemon process; WebKit child-process attribution is unavailable.

A torch that will not be aimed by a hundred parallel agents needs a governor, not an
outage.

- **Temper** — per-session resource ceilings enforced by the daemon: `--rss 64mb`,
  `--cpu 10%`, `--wall 8s`. Breaching a ceiling fails the command with a specific exit
  code instead of pushing the Mac into swap. Defaults tuned for a 24 GB machine running
  several agents beside LM Studio.
- **Quench** — freeze a live session to disk (DOM, form state, scroll, history) and thaw
  it later, hours or days on. Cold storage for work a human would lose by closing a tab.
  Blue-flame sessions are exempt.
- **Refractory** — the heat-resistant lining: global concurrency queue, per-host polite
  rate limit, `robots.txt` honoured by default (`--ignore-robots` for a session the
  operator owns), and a hard deny on downloading executables and archives unless
  `--allow-download` names an extension.
- **Gauge** — `bt gauge` prints the thermal state: sessions, queue depth, daemon RSS and
  physical footprint, ember bytes, and what temper would refuse right now. WebKit child
  RSS, aggregate browser physical memory, and per-session attribution remain unavailable
  and are reported as such rather than inferred as zero.
- **Flue** — per-session request control, the damper on individual requests: `--block
  <pattern>`, `--mock <pattern> <file>`, and `--header Name: value`. Fixtures make an
  agent's test reproducible and keep a page from reaching a host the session never
  declared.
- **Fetch** — `bt fetch <url> --to <path>` is the deliberate exception to refractory's
  download deny: it names the destination, records the SHA-256 in Ash, and refuses to
  overwrite without `--force`.

### Phase 7 — Torchlight and Flame graph (v0.8)

> **Status: complete.** `flame` emits DNS/connect/TLS/TTFB/DOM/text phase timings
> (network phases from a `URLSessionTaskMetrics` probe); `watch` streams the beam
> to the terminal; `run` executes `.btl` scripts as NDJSON with line-numbered
> failures.

- **Flame graph** — real phase timings per navigation (DNS / connect / TLS / TTFB /
  first-byte-to-text / DOM ready / settled), emitted as JSON that an agent can read and a
  human can plot. No Safari Web Inspector needed, no trace file format to learn.
- **Torchlight** — a terminal viewer for humans watching an agent work: `bt watch <id>`
  streams the current beam into the terminal with block ids in the gutter and the last
  action highlighted. Read-only. It exists so a person can see what the torch is aimed at
  without opening a browser.
- **Batch scripts** — `bt run session.btl`, a line-oriented script language:

  ```
  # find the cheapest fare, then stop
  @nozzle travel
  @temper rss=96mb wall=20s
  ignite https://flights.example/search
  read --format outline
  click b41
  wait-for "Results"
  beam --grep "CNY"
  snuff
  ```

  One line per action, first failure exits non-zero with the line number, everything
  printed as NDJSON so it can be piped to `jq`.

### Phase 8 — v1.0, Distribution and agent surface

> **Status: complete except signing/notarization.** `bt mcp` serves MCP over stdio
> with `ignite`, `beam`, `click`, `flicker`, and `snuff`; typed Python and
> TypeScript SDKs wrap the CLI; the contract is frozen at 1.0.0. The universal
> binary, DMG, and Homebrew cask are templated; signing and notarization need
> Developer ID credentials and are run by `scripts/package.sh` /
> `scripts/notarize.sh`.

- Signed and notarized universal binary; `brew install --cask blowtorch` from a tap.
- **MCP server** — `bt mcp` speaks Model Context Protocol over stdio, exposing `ignite`,
  `beam`, `click`, `flicker`, `snuff` as tools with JSON schemas. One process, no HTTP,
  no port allocation, no browser download — the whole pitch in a single command.
- Thin SDKs (`blowtorch-py`, `blowtorch-ts`) that are just typed wrappers over the CLI
  contract, so an agent can also drive it in-process without a shell.
- Contract freeze: the NDJSON schema, exit codes, and verb set become semver-guaranteed.

---

### Phase 9 — Agent intelligence (v1.1)

> **Status: complete.** Semantic locators (`locate`, `act`) resolve role and
> accessible name against the same beam as stable block ids, refuse ambiguous
> targets, and re-resolve after navigation. `forms` summarizes boundaries,
> validation, submit controls, and missing required values without exposing field
> values. `monitor` polls the live DOM under a bounded timeout and returns only
> changes; `collect` researches explicit URLs with controlled concurrency,
> provenance, dedupe, and partial-failure reporting. `diagnose` uses public
> WebKit/DOM interfaces and states its limits. Human approvals bind to the exact
> session, action, target, and TTL and are single-use. Optional local site memory
> is bounded, domain-separated, and validated against the live page before use.
> The `.btl` runner gained variables, captures, assertions, conditionals,
> includes, retries, explicit failure modes, named sessions, and line-numbered
> diagnostics. All additions are additive; v1.0 fields and exit codes are
> unchanged.

- **Semantic model.** `read` blocks carry best-effort accessibility and form
  metadata. Native HTML state and ARIA attributes are used; the full WebKit
  accessibility tree is not a public web-content API, so absent means unknown.
- **Semantic locators.** Exact normalized matching wins; fuzzy matching is
  explicit; ambiguity returns candidates; `--nth` is intentional selection.
- **Forms.** Field names, labels, types, required/disabled state, validity,
  missing required values, submit controls, and dialog/modal state. Values are
  never included, and fills into secret fields are redacted from Ash.
- **Monitoring.** Local DOM polling, 100 ms floor, hard timeout and poll caps, no
  background service. Conditions: text, gone, changed block, URL, title, any.
- **Research.** Explicit URLs only, 1–8 concurrent pages capped by
  `max_concurrency`, per-page provenance, cross-page dedupe, bounded blocks/text,
  fixed-order results, and session cleanup unless `--keep`.
- **Diagnostics.** URL/title/status, navigation state, DOM readiness, console
  ring buffer, Performance Resource Timing, extraction state, and explicit
  limitations (no request/response bodies, no complete failure list).
- **Approvals.** Explicit policy or per-call request; TTL; single use; scope
  mismatch refused; decisions and consumption recorded in Ash; there is no MCP
  tool to approve or reject a request (an agent can request one via `act` and
  present an approved id).
- **Memory.** Off by default, local only, bounded, expiring, per-host; stores
  non-secret roles/names/paths; always re-validates against the live page.
- **Automation.** Deterministic `.btl` additions; includes are depth- and
  cycle-checked; no expressions or arbitrary code execution.

## CLI contract

Every verb supports `--json`. Exit codes are part of the interface.

### Grammar and global flags

```
bt <verb> [arguments] [flags]
```

- `--json` is the default whenever stdout is not a TTY; `--format human` restores the
  pretty view.
- `--format json|ndjson|markdown|text|outline` selects the payload shape. `ndjson` is the
  streaming default for `logs`, `watch`, `ash tail`, and `run`.
- `--quiet` suppresses progress and warnings; `--no-color` is implied when not a TTY.
- `--timeout 8s` bounds the whole command, not just the network; a timeout exits 2.
- `--yes` is required for destructive verbs (`snuff --all`, `fume`, `quench --drop`) when
  stdin is not a TTY.
- `--dry` previews a destructive verb and returns the same shape with `"applied": false`.
- Data goes to stdout; diagnostics, progress, and daemon stderr go to stderr.
- `bt help <verb>` and `bt completions <shell>` are generated from the same command table
  as the man page, so the docs cannot drift from the binary.

### Exit codes

| Code | Meaning |
|---|---|
| 0 | ok |
| 1 | usage / bad arguments |
| 2 | page failure (DNS, TLS, HTTP ≥ 400, timeout) |
| 3 | selector or block id not found |
| 4 | temper ceiling hit (rss / cpu / wall) |
| 5 | refused by policy (robots, download deny, socket lockout) |
| 6 | daemon unavailable |
| 7 | interrupted by signal (SIGINT / SIGTERM) |
| 8 | internal error (daemon bug; the response carries a `trace` id) |

v1.1 adds error codes without adding exit codes: `ambiguous_target` is exit 1,
`assertion_failed` is exit 2, and `approval_required` / `approval_invalid` are
exit 5. `memory_not_found` is exit 3.

Success and failure are both NDJSON objects; errors never print a bare stack trace:

```json
{"ok":false,"error":{"code":"block_not_found","message":"no block b12 in session 4f2a","hint":"run bt outline 4f2a"}}
```

A successful `ignite`:

```json
{"ok":true,"session":"4f2a","url":"https://example.com/final","status":200,
 "engine":"WebKit 626","source":"network","truncated":false,"total_blocks":37,
 "timing":{"dns_ms":4,"connect_ms":21,"tls_ms":38,"ttfb_ms":96,"text_ms":211}}
```

Field names, ordering and the meaning of `ok` never change inside a major version.

---

## Reused from Dormouse

Moved into `Sources/BlowtorchCore` during the remake, otherwise unchanged, because they
were already right:

| From Dormouse | Becomes in Blowtorch |
|---|---|
| `Engine/PageConfiguration.swift` | the single off-screen `WKWebView` config every session shares |
| `Engine/ContentRuleStore.swift` + Rust blocklist compiler | native ad/tracker blocking, still compiled once and cached by content hash |
| `Engine/NavigationPreheat.swift` | **Preheat** in Phase 2 |
| `Browser/SessionHistory.swift` snapshot format | **Quench**'s on-disk session format |
| `Browser/TabSession.swift` model | the session record `bt ps` prints |
| resident-budget / memory-pressure shedding | **Temper** and **Gauge** |

Deleted in the remake, not ported: the SwiftUI chrome (`Chrome/`, `App/`), `Browser/`
(split view, bookmarks, downloads UI, session restore), and the Xcode project itself.
They are the part of Dormouse a machine has no use for. The last GUI build stays at tag
`dormouse-1.4.5` for reference; `main` does not carry it.

---

## Milestones

| Version | Name | Ships |
|---|---|---|
| 0.1 | Strike | SwiftPM remake and Xcode project deletion, daemon + socket, `ignite` / `ps` / `snuff`, `assay` / `tune` / `calibrate`, completions, idle exit |
| 0.2 | Beam | beam text + block ids, outline, fill / click / press, truncation schema |
| 0.3 | Pilot light | warm pool, damper, ember cache, preheat |
| 0.4 | Spark | `eval`, solder bundles, fume |
| 0.5 | Nozzle | identities, blue flame, export / import |
| 0.6 | Flicker | token diffs, ash log, ash replay |
| 0.7 | Temper | resource ceilings, quench / thaw, refractory queue, gauge |
| 0.8 | Torchlight | phase timings, terminal viewer, `.btl` batch scripts |
| 1.0 | Blowtorch | signed cask, `bt mcp`, SDKs, frozen contract |
| 1.1 | Intelligence | semantic locators, forms, bounded monitoring, multi-URL research, diagnostics, approvals, optional site memory |

Each milestone is done when: the verbs work, `bt gauge` shows the constraint table above
still holds, an Ash replay of the milestone's own test script passes twice in a row, and
the daemon survives a kill -9 without losing a quenchable session.

---

## Open questions

1. **Tabs vs. sessions.** A UI browser has tabs; Blowtorch has sessions with a stable id.
   Does an agent ever need ordered tabs, or is that a human concept we should not port?
2. **Beam extraction.** WebKit's accessibility tree is faithful but slow on heavy pages.
   Readability heuristics are fast but lie. v1.1 keeps one deterministic walk and adds
   best-effort accessibility/form metadata rather than a second extractor; revisit only
   if a real workflow needs a different trade-off.
3. **`bt mcp` transport.** stdio is simple and portable; a local HTTP MCP endpoint is what
   more clients expect. Stdio first, HTTP only if a real client demands it.
4. **Quench portability.** Snapshotting a WebKit session across macOS versions is fragile.
   Do we promise thaw-on-this-machine, or thaw-on-this-major-version?
5. **Where the blocklist lives.** Bundled (8 MB binary budget says no) or fetched once on
   install and cached under `~/.blowtorch/` (network on install, but the binary stays tiny)?
