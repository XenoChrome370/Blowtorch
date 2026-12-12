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
| Cold command latency | **≤ 120 ms** (`bt status` with the daemon asleep) | Agents poll. A 400 ms poll tax adds up over a hundred calls |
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

## Feature set

### Phase 0 — Skeleton (v0.1, "Strike")

The torch strikes and holds a flame. No features, just the shape of one.

- `blowtorchd` accessory app bundle + `bt` client, Unix socket, newline-delimited JSON
  request/response, 0600 socket, per-uid lockout.
- **Ignite** / **Snuff** — session lifecycle. `bt ignite <url>` returns a session id, title,
  final URL, status code and a coarse phase timing. `bt snuff <id>` tears the session down
  and reports what it freed (`rss_before`, `rss_after`, `pages_surviving`).
- **Sessions list** — `bt ps` prints live sessions, age, last action, and RSS.
- Idle watchdog: no requests for 10 minutes → sessions quench and the daemon exits.
- Reuses Dormouse's `PageConfiguration` and `ContentRuleStore` as-is.

### Phase 1 — Beam (v0.2)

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
- Truncation is a schema, not a surprise: every response carries `truncated`,
  `total_blocks`, and a resume cursor.

### Phase 2 — Pilot light and Ember (v0.3)

- **Pilot light** — a resident-but-idle daemon holding one warm WebKit process pool, so
  the first command after an hour of silence still costs ~200 ms instead of ~1.5 s. The
  pilot light is a *state*, not a process: memory drops to a floor, and the daemon drains
  to zero after its damper window.
- **Damper** — `bt damper` reports and sets the idle window, redraws the memory floor, and
  shows what would be dropped if it fired now.
- **Ember** — the warm page cache: serialized DOM + extracted text for recently read
  pages, keyed by URL and content hash. `bt read` on an ember hit skips the network
  entirely and says so in the response (`"source": "ember"`). `bt ember list`, `bt ember
  drop`. Bounded by count and by bytes, default 32 MB, evicting oldest-first.
- **Preheat** — declared in the manifest of a script (`@preheat next.html`). Blowtorch
  resolves DNS *and* opens TCP/TLS idle sockets ahead of the next navigation, continuing
  Dormouse's pre-resolution trick in a context where a human is not hovering a link.

### Phase 3 — Spark, Solder, Fume (v0.4)

- **Spark** — run one JavaScript expression in a live page and return the result as JSON.
  Wall-clock and CPU capped (default 250 ms), no network side effects unless
  `--allow-net`, and every spark is logged to **Ash** with its duration.
- **Solder** — weld a live page into a self-contained offline bundle: one HTML file with
  inlined CSS, fonts, and images, plus a `manifest.json` listing every asset and its hash.
  Deterministic output (sorted, normalized) so two runs of the same page diff to nothing.
- **Fume** — clear the residue: cookies, storage, cache, and ember entries for a nozzle or
  a whole profile, with a preview (`--dry`) that lists exactly what would be destroyed.

### Phase 4 — Nozzle, Blue flame (v0.5)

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

### Phase 5 — Flicker and Ash (v0.6)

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
- **Gauge** — `bt gauge` prints the thermal state: sessions, queue depth, RSS by session,
  ember bytes, and what temper would refuse right now.

### Phase 7 — Torchlight and Flame graph (v0.8)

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

- Signed and notarized universal binary; `brew install --cask blowtorch` from a tap.
- **MCP server** — `bt mcp` speaks Model Context Protocol over stdio, exposing `ignite`,
  `beam`, `click`, `flicker`, `snuff` as tools with JSON schemas. One process, no HTTP,
  no port allocation, no browser download — the whole pitch in a single command.
- Thin SDKs (`blowtorch-py`, `blowtorch-ts`) that are just typed wrappers over the CLI
  contract, so an agent can also drive it in-process without a shell.
- Contract freeze: the NDJSON schema, exit codes, and verb set become semver-guaranteed.

---

## CLI contract

Every verb supports `--json`. Exit codes are part of the interface.

| Code | Meaning |
|---|---|
| 0 | ok |
| 1 | usage / bad arguments |
| 2 | page failure (DNS, TLS, HTTP ≥ 400, timeout) |
| 3 | selector or block id not found |
| 4 | temper ceiling hit (rss / cpu / wall) |
| 5 | refused by policy (robots, download deny, socket lockout) |
| 6 | daemon unavailable |

```json
{"ok":true,"session":"4f2a","url":"https://example.com/final","status":200,
 "engine":"WebKit 626","source":"network","truncated":false,"total_blocks":37,
 "timing":{"dns_ms":4,"connect_ms":21,"tls_ms":38,"ttfb_ms":96,"text_ms":211}}
```

Field names, ordering and the meaning of `ok` never change inside a major version.

---

## Reused from Dormouse

Carried over unchanged, because they were already right:

| From Dormouse | Becomes in Blowtorch |
|---|---|
| `Engine/PageConfiguration.swift` | the single off-screen `WKWebView` config every session shares |
| `Engine/ContentRuleStore.swift` + Rust blocklist compiler | native ad/tracker blocking, still compiled once and cached by content hash |
| `Engine/NavigationPreheat.swift` | **Preheat** in Phase 2 |
| `Browser/SessionHistory.swift` snapshot format | **Quench**'s on-disk session format |
| `Browser/TabSession.swift` model | the session record `bt ps` prints |
| resident-budget / memory-pressure shedding | **Temper** and **Gauge** |

Kept in the tree for reference only, not ported: the SwiftUI chrome (`Chrome/`, `App/`),
split view, bookmarks, and downloads UI. They are the part of Dormouse a machine has no
use for — deleted once the CLI reaches parity.

---

## Milestones

| Version | Name | Ships |
|---|---|---|
| 0.1 | Strike | daemon + socket + `ignite` / `ps` / `snuff`, idle exit |
| 0.2 | Beam | beam text + block ids, outline, fill / click / press, truncation schema |
| 0.3 | Pilot light | warm pool, damper, ember cache, preheat |
| 0.4 | Spark | `eval`, solder bundles, fume |
| 0.5 | Nozzle | identities, blue flame, export / import |
| 0.6 | Flicker | token diffs, ash log, ash replay |
| 0.7 | Temper | resource ceilings, quench / thaw, refractory queue, gauge |
| 0.8 | Torchlight | phase timings, terminal viewer, `.btl` batch scripts |
| 1.0 | Blowtorch | signed cask, `bt mcp`, SDKs, frozen contract |

Each milestone is done when: the verbs work, `bt gauge` shows the constraint table above
still holds, an Ash replay of the milestone's own test script passes twice in a row, and
the daemon survives a kill -9 without losing a quenchable session.

---

## Open questions

1. **Tabs vs. sessions.** A UI browser has tabs; Blowtorch has sessions with a stable id.
   Does an agent ever need ordered tabs, or is that a human concept we should not port?
2. **Beam extraction.** WebKit's accessibility tree is faithful but slow on heavy pages.
   Readability heuristics are fast but lie. Ship both and let `--extractor` pick, or pick
   one and make it excellent?
3. **`bt mcp` transport.** stdio is simple and portable; a local HTTP MCP endpoint is what
   more clients expect. Stdio first, HTTP only if a real client demands it.
4. **Quench portability.** Snapshotting a WebKit session across macOS versions is fragile.
   Do we promise thaw-on-this-machine, or thaw-on-this-major-version?
5. **Where the blocklist lives.** Bundled (8 MB binary budget says no) or fetched once on
   install and cached under `~/.blowtorch/` (network on install, but the binary stays tiny)?
