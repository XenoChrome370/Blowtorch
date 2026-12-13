# Blowtorch

A headless-first, very lightweight browser that agents drive from a CLI.

Blowtorch keeps the WebKit engine work that made Dormouse fast — one process pool,
native content-rule blocking, pre-resolved hosts — and drops the window. Pages load in
off-screen `WKWebView`s inside a resident daemon, and a thin `bt` client opens, lists,
and tears them down over a Unix socket. See [ROADMAP.md](ROADMAP.md) for the full design.

> **Status: v1.0 (Phases 5–8).** The contract is frozen. Flicker change detection,
> the Ash audit trail (tail/stats/replay), the Temper/Quench/Refractory/Gauge/Flue/
> Fetch governors, Flame phase timings, the Torchlight terminal viewer, the `.btl`
> batch runner, and the `bt mcp` Model Context Protocol server are all wired through
> the daemon and CLI. Blue-flame sessions stay ephemeral; everything else can be
> quenched and thawed.
>
> Earlier phases (Strike, Beam, Pilot light, Spark, Nozzle) are complete and their
> verbs remain unchanged.

## Shape

```
blowtorchd   resident engine: one WebKit process pool, off-screen pages,
             Unix socket ~/.blowtorch/run/torch.sock (0600)
bt           thin CLI client: parses argv, sends one NDJSON request, prints the reply
```

`blowtorchd` is an accessory-policy app bundle (`LSUIElement`), so WebKit gets the AppKit
run loop it expects while nothing is ever shown. `bt` never links WebKit.

If the daemon is not running, `bt` starts it on demand and leaves it idle. `bt up`,
`bt down`, and `bt restart` let an agent own that lifecycle explicitly.

## Repository

```
Package.swift
Sources/
  BlowtorchProtocol/   request/response types, NDJSON codec, config types, paths
  BlowtorchCore/       off-screen WKWebView host, blocklist, preheat, daemon
    Daemon/            lifecycle + request dispatch, plus one extension file per
                       verb family (Beam, Actions, Nozzle, Ash, Quench, …)
  blowtorchd/          resident daemon executable
  bt/                  CLI executable (never links WebKit)
Tests/
  BlowtorchProtocolTests/
  BlowtorchCoreTests/
  BTCliTests/
rust/                  build-time EasyList → WebKit content-rule compiler
sdks/
  python/              typed wrapper that spawns `bt --json`
  typescript/          typed wrapper that spawns `bt --json`
scripts/               bundle, sign, notarize, blocklist refresh, cask template
```

## Requirements

- macOS 14+
- Xcode 15.3+ / Swift 5.10+ (`swift` must be the Xcode toolchain; the Command Line
  Tools alone do not ship XCTest)
- Rust only when refreshing the blocklist or running the compiler tests

## Build

```bash
swift build
swift test
```

For a runnable daemon bundle and CLI:

```bash
./scripts/bundle-daemon.sh
build/bin/bt help
```

The script writes `build/blowtorchd.app` and `build/bin/bt`. Point the client at the
bundled daemon when running outside an install:

```bash
BLOWTORCH_DAEMON="$PWD/build/blowtorchd.app/Contents/MacOS/blowtorchd" build/bin/bt up
```

## Quick start

```bash
bt ignite https://example.com --json
bt read 4f2a --format markdown      # blocks carry stable ids
bt outline 4f2a                    # headings + interactive elements
bt find 4f2a refund                # matching block ids
bt click 4f2a b12                  # act by block id
bt snuff 4f2a
bt assay
bt calibrate
```

`--json` is the default whenever stdout is not a TTY. Exit codes are part of the
interface; see `bt help` or the CLI contract in [ROADMAP.md](ROADMAP.md#cli-contract).

## Commands

| Verb | What it does |
|---|---|
| `ignite <url>` | Open a URL in a new off-screen session; returns id, title, final URL, status, timing |
| `snuff <id>` / `snuff --all` | Tear sessions down; reports `rss_before`, `rss_after`, `pages_surviving` |
| `ps` | List live sessions, age, last action, RSS |
| `read <id\|url>` | Page as markdown/text with stable block ids; `--max`, `--cursor`, `--refresh` |
| `outline <id>` | Headings and interactive elements, one line each |
| `find <id> <text>` | Matching block ids plus context; literal by default, `--regex` opt-in |
| `click` / `fill` / `press` / `select` / `upload` | Act on a block id from an outline |
| `wait-for <id> <text>` | Poll until text appears |
| `back` / `forward` / `reload` / `goto` | Move an existing session without a new ignite |
| `look <id>` | Write a PNG to `~/.blowtorch/looks` and print the path |
| `damper [--set 15m]` | Report or set the idle window and RSS ceiling |
| `ember list\|drop [--all]` | Inspect or clear the warm page cache |
| `preheat <url>` | Warm DNS for the next navigation |
| `spark <id> <expr>` / `eval` | Run one JavaScript expression, capped and logged to Ash; `--allow-net` |
| `solder <id> [--to <dir>]` | Weld a page into `index.html` + deterministic `manifest.json` |
| `fume [<nozzle>] [--profile]` | Clear cookies, storage, cache, ember; `--dry` lists the target |
| `nozzle list\|create\|info\|rm` | Manage identities (user-agent, headers, blue flame) |
| `export-nozzle` / `import-nozzle` | Signed archive handoff of a nozzle |
| `cookies <id> list\|get\|set\|delete` | Inspect or repair the session's cookie jar |
| `storage <id> list\|get\|set\|delete` | Inspect or repair local/session storage |
| `headers <id> [--reveal]` | Request/response headers; secrets redacted by default |
| `flicker <id> [--since hash]` | Only the blocks that changed since a previous read; cheap ETag/Last-Modified pre-check |
| `ash tail\|stats\|replay` | Audit trail: events, cost accounting, and replay of a session's actions |
| `quench <id> [--as name]` / `thaw <name>` | Freeze a session to disk and restore it later (blue flame exempt) |
| `gauge` | Thermal state: sessions, queue depth, RSS, ember bytes, what temper would refuse |
| `fetch <url> --to <path>` | Deliberate download; records SHA-256 in Ash, refuses overwrite without `--force` |
| `flame <id> [--recheck]` | DNS/connect/TLS/TTFB/DOM/text phase timings as JSON |
| `watch <id>` | Read-only terminal view of the beam, last action highlighted |
| `run <script.btl>` | Line-oriented batch script; first failure exits non-zero with a line number |
| `mcp` | Model Context Protocol server over stdio (ignite, beam, click, flicker, snuff) |
| `up` / `down` / `restart` | Own the daemon lifecycle |
| `ping` | Daemon pid, uptime, and live session count |
| `logs [--follow] [--lines N]` | Print the daemon log |
| `assay` | Health report; exits non-zero when a load-bearing check fails |
| `tune get\|set\|list\|reset` | Edit `~/.blowtorch/config.json`; the daemon hot-reloads it |
| `calibrate` | Measure the constraint table and print pass/fail per budget |
| `completions bash\|zsh\|fish` | Generated from the same command table as help |
| `help [verb]` | Flags, exit codes, and one example; works offline |

Global flags: `--json`, `--format json|ndjson|markdown|text|outline|human`, `--quiet`,
`--no-color`, `--timeout 8s`, `--yes`, `--dry`.

`ignite` also takes the governor flags: `--rss 64mb`, `--cpu 10%`, `--wall 8s`
(per-session ceilings), `--block <pattern>` (block matching sub-resources),
`--mock <pattern>=<file>` (answer the main document from a file),
`--header "Name: value"`, `--allow-download <ext>`, and `--ignore-robots`.

## Daemon and files

Everything lives under `~/.blowtorch` (override with `BLOWTORCH_HOME`):

| Path | Purpose |
|---|---|
| `run/torch.sock` | NDJSON socket, mode `0600`, same-uid peers only |
| `run/torch.lock` | Per-uid `flock`; one daemon at a time |
| `config.json` | Tune values, mode `0600` |
| `blowtorchd.log` | Diagnostics; `bt logs` reads it |
| `cache/` | WebKit's compiled content-rule cache |
| `ember/` | Serialized DOM + beam for recently read pages, keyed by URL |
| `looks/` | PNG snapshots written by `bt look`; never inlined |
| `nozzles/<name>/nozzle.json` | Identity metadata and the WebKit store identifier |
| `bundles/` | Default destination for `bt solder` |
| `quenched/` | Frozen sessions written by `bt quench`, restored by `bt thaw` |
| `downloads/` | Suggested destination for `bt fetch` |
| `keys/id_ed25519` | Signing key for nozzle archives (mode `0600`) |
| `ash.jsonl` | Audit trail: navigations, actions, sparks, fetches, solder, quench/thaw, temper |

The idle watchdog quenches every session and exits after `damper_seconds` (default 600)
with no requests. The daemon accepts exactly one request per connection and answers with
one line of sorted-key NDJSON.

## Configuration

```json
{
  "version": 1,
  "default_format": "json",
  "default_nozzle": "default",
  "damper_seconds": 600,
  "rss_ceiling_bytes": 20971520,
  "block_ads": true,
  "preheat": true,
  "ember_max_bytes": 33554432,
  "ember_max_count": 128,
  "read_max_blocks": 80,
  "temper_rss_bytes": 268435456,
  "temper_cpu_percent": 100,
  "temper_wall_seconds": 30,
  "max_concurrency": 4,
  "host_rate_ms": 250,
  "respect_robots": true,
  "download_allow": [],
  "verbs": {}
}
```

`bt tune set` parses JSON scalars, so `true`, `900`, and `markdown` do the obvious thing;
anything else is a string. Per-verb defaults use dotted keys such as
`bt tune set verbs.ignite.private true`. `default_nozzle` names the identity
`ignite`/`read` use when `--nozzle` is omitted.

## Beam and Ember

`read` walks the DOM, emits headings, paragraphs, list items, links, and form
controls, and assigns stable `b1`, `b2`, … ids. A re-read of an unchanged page
assigns the same ids, so an agent can act by id instead of guessing selectors.
Every response carries `truncated`, `total_blocks`, and a `cursor` to resume;
`--format text|markdown|outline` picks the surface, and `--json` carries all of
them plus the raw blocks.

Actions (`click`, `fill`, `press`, `select`, `upload`) address a block id and
report `navigated`, the new URL, and the page title. A navigation verb
(`goto`, `back`, `forward`, `reload`) reuses the session, so a script does not
pay for a fresh id. Block ids are stamped by the most recent `read`/`outline`/
`find`/`wait-for`; re-read after a navigation.

Ember stores the serialized DOM and extracted blocks for each read under
`~/.blowtorch/ember`, bounded by `ember_max_count` and `ember_max_bytes`,
evicting oldest-first. `bt read <url>` on a hit returns without touching the
network and reports `"source": "ember"`; `--refresh` forces a fetch. Uploads
use WebKit's file-panel delegate, which is the programmatic equivalent of a
person choosing the named files.

## Spark, Solder, Fume

`bt spark <id> '<expression>'` evaluates one expression in the live page and
returns `value`, `type`, and `duration_ms`. The wall-clock cap (default 250 ms)
is enforced by racing evaluation; JavaScript already running cannot be
preempted. Network entry points (`fetch`, XHR, WebSocket, `sendBeacon`) are
blocked unless `--allow-net`. Every spark appends a line to `ash.jsonl`.

`bt solder <id>` welds the current document into one offline HTML file with
CSS, fonts, images, and scripts inlined as data URIs, plus a `manifest.json`
listing every asset, its status (`inlined`/`failed`), and its SHA-256. Output is
deterministic: no timestamps, sorted assets and keys, so two runs diff to
nothing. Assets that fail to fetch stay external and are recorded as `failed`.

`bt fume` clears cookies, storage, cache, and ember for one nozzle or
`--profile` for all of them. `--dry` returns the same shape with the exact
cookies, ember URLs, and storage keys that would be destroyed; applying it
requires `--yes`.

## Nozzles and blue flame

A nozzle is the identity a session burns through: a WebKit data store keyed by
the UUID in `~/.blowtorch/nozzles/<name>/nozzle.json`, plus user-agent, proxy,
and headers. WebKit keeps the cookie/storage bytes in its own app container under
that identifier; the directory is the portable descriptor, and `export-nozzle`
/ `import-nozzle` is how cookies move between machines. `bt ignite --nozzle
research` reuses that identity; `--nozzle none` gets a fresh in-memory store
every time; `--blue` (or a nozzle created with `--blue`) does the same but marks
the session as a blue flame. `bt nozzle list|create|info|rm` manages them.

`bt export-nozzle <name> --to <path>` writes an Ed25519-signed archive of the
identity descriptor and cookies (plus storage when a live session exists).
`bt import-nozzle <path> [--as <name>]` verifies the signature before installing
cookies into the target nozzle. The signature detects tampering; the archive
carries its own public key, so trust the transport rather than treating it as a
third-party certificate. `bt cookies` and `bt storage` repair an identity
without a devtools pane. `bt headers` prints the current document's request and
response headers with `Authorization` and `Cookie` redacted unless `--reveal`
is combined with a TTY or `--yes`.

WebKit exposes no public per-view proxy or arbitrary request-header API, so the
nozzle's `proxy` and `headers` are stored and applied to solder's asset fetches;
document navigation keeps WebKit's own headers and the system proxy.

## Flicker and Ash

`bt flicker <id>` re-reads a session and returns only the changed blocks. Identical
blocks are matched first, then same-position blocks with a new value are reported
as `~` with a word-level diff (`{-old-}` / `{+new+}`), and the rest are `+`/`-`
with their block ids. The cheap pre-check sends one conditional request using the
`ETag`/`Last-Modified` the page already returned; a `304` answers `changed:false`
without reloading or extracting. `--since <hash>` compares against a stored page
version instead of the latest read.

`ash.jsonl` records navigations, actions, sparks, fetches, solder bundles, quench
/ thaw, and temper breaches. `bt ash tail [--follow]` prints events, `bt ash
stats` totals requests, bytes, blocked trackers, and sparks, and `bt ash replay
<session> [--dry] --nozzle name` re-runs a session's action list against a fresh
identity. Replay stops at the first failure and reports the step number.

## Temper, Quench, Refractory

`--rss/--cpu/--wall` attach ceilings to a session. The daemon checks them at
command boundaries and fails with exit 4 (`temper_ceiling`) instead of pushing the
machine into swap. RSS and CPU are process-wide because WebKit runs pages in
child processes; `gauge` reports exactly that. `bt quench <id> --as name` freezes
the DOM, form state, scroll, and history to `quenched/` and tears the session down
(`--keep` leaves it running); `bt thaw name` restores it. Blue-flame sessions are
exempt from quench by design.

Refractory runs a global concurrency queue (`max_concurrency`), spaces requests
per host (`host_rate_ms`), honours `robots.txt` unless `--ignore-robots` is passed
for a page you own, and refuses executables and archives. `bt fetch <url> --to
<path>` is the explicit escape hatch: it names the destination, records the
SHA-256 in Ash, and refuses to overwrite without `--force`. `bt gauge` prints the
thermal state.

## Flame and Torchlight

`bt flame <id>` prints every navigation phase as JSON: `dns_ms`, `connect_ms`,
`tls_ms`, `ttfb_ms`, `dom_ready_ms`, `text_ms`, `settled_ms`, plus a `phases`
array an agent can plot. WebKit does not expose DNS/connect/TLS, so the daemon
runs one cheap HEAD probe with `URLSessionTaskMetrics` and labels the result
`"probe": "urlsession"`; `--recheck` probes again. `ignite` and navigation verbs
include the same `flame` object.

`bt watch <id>` polls `read` and paints the beam with `bN` ids in the gutter, a
`▶` on the last action's block, and a footer; it is read-only and exists so a
person can see what the torch is aimed at.

## Batch scripts and MCP

`bt run session.btl` executes a line-oriented script. `@nozzle`, `@temper`, and
`@preheat` set defaults; each command line reuses the normal parser; the runner
threads the session id between commands. Every response is printed as one NDJSON
object with `line` and `verb`, so `bt run` pipes straight into `jq`. The first
failure stops the run with that command's exit code and line number.

```
# find the cheapest fare, then stop
@nozzle travel
@temper rss=96mb wall=20s
ignite https://flights.example/search
read --format outline
click b41
wait-for "Results"
read --grep CNY
snuff
```

`bt mcp` speaks Model Context Protocol over stdio. It exposes `ignite`, `beam`
(`read`), `outline`, `find`, `click`, `fill`, `press`, `select`, `wait_for`,
`back`, `forward`, `reload`, `goto`, `look`, `flicker`, and `snuff` as
JSON-schema tools — one process, no HTTP, no port allocation. `look` returns
the screenshot as native MCP image content alongside its metadata. Every tool
still goes through the same socket and daemon. File upload and arbitrary
JavaScript remain CLI-only.

## SDKs and the frozen contract

`sdks/python` and `sdks/typescript` are thin typed wrappers over the CLI contract:
spawn `bt --json`, parse one NDJSON object, and return it. They add no behaviour
of their own.

As of 1.0 the NDJSON schema, the exit-code table, and the verb set are semver-
guaranteed: fields, `ok` semantics, and exit codes do not change inside a major
version. New fields may be added.

## Blocklist

`scripts/update-blocklist.sh` downloads EasyList and EasyPrivacy, keeps the simple
`||host^` rules, and commits the raw-DEFLATE artifact at
`Sources/BlowtorchCore/Resources/Blocker/blocker.deflate`. A normal build needs no Rust
and no network; WebKit compiles the list once and caches it by content hash.

## Distribution

`scripts/package.sh` builds universal binaries, wraps the daemon, signs both with a
Developer ID, and writes `dist/Blowtorch-<version>.dmg`. Then:

```bash
./scripts/notarize.sh dist/Blowtorch-<version>.dmg
```

You need a 10-character team ID (`BLOWTORCH_TEAM_ID=…`), a Developer ID Application
certificate, and notary credentials. No credentials are stored in this repository.

`scripts/Casks/blowtorch.rb` is the Homebrew cask template: fill in the release
URL owner and the DMG's `sha256`, then `brew install --cask blowtorch` from a tap.
Signing and notarization are the only steps that need credentials; everything
else is `swift build`.

## Calibration

`bt calibrate` measures what it can from inside the daemon — idle RSS, resident binary
size, socket mode, blocklist state, and the newest warm page timing — and the client adds
the command round-trip. Budgets come from [ROADMAP.md](ROADMAP.md#design-constraints).
Phase 0 reports a miss rather than hiding it: WebKit's own resident frameworks dominate
the idle-RSS number until the pilot-light work in Phase 2.

## Tests

```bash
swift test
cargo test --manifest-path rust/Cargo.toml
```

`.github/workflows/ci.yml` runs `swift build`, `swift test`, and the Rust tests.
