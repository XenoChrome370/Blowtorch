# Blowtorch

A headless-first, very lightweight browser that agents drive from a CLI.

Blowtorch keeps the WebKit engine work that made Dormouse fast — one process pool,
native content-rule blocking, pre-resolved hosts — and drops the window. Pages load in
off-screen `WKWebView`s inside a resident daemon, and a thin `bt` client opens, lists,
and tears them down over a Unix socket. See [ROADMAP.md](ROADMAP.md) for the full design.

> **Status: v1.1 (agent intelligence).** Semantic locators (`locate`, `act`),
> structured form understanding (`forms`), bounded condition monitoring
> (`monitor`), multi-URL research (`collect`), page diagnostics (`diagnose`),
> human approvals (`approvals`), and optional local site memory (`memory`) are
> wired through the daemon, CLI, MCP, and SDKs. The v1.0 contract is unchanged:
> every addition is additive, and existing verbs, fields, block ids, sessions,
> and exit codes keep their meaning.
>
> Earlier phases (Strike, Beam, Pilot light, Spark, Nozzle, Flicker, Temper,
> Torchlight, MCP/SDKs) are complete and their verbs remain unchanged.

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
    Beam/              DOM walk, semantic locators, form summaries, page scripts
    Approval/          human approval records with TTL and single use
    Memory/            optional local-only site knowledge
    Monitor/           bounded condition evaluation
    Research/          multi-URL collection and deduplication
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
scripts/               bundle, package, blocklist refresh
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
bt locate 4f2a --role button --name "Sign in"
bt act 4f2a --role button --name "Sign in" --action click
bt forms 4f2a                      # fields, validation, missing required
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
| `snuff <id>` / `snuff --all` | Tear sessions down; reports daemon RSS/physical-footprint samples before and after, signed changes, and surviving pages |
| `ps` | List live sessions, age, and last action; per-session memory attribution is unavailable |
| `read <id\|url>` | Page as markdown/text with stable block ids; `--max`, `--cursor`, `--refresh` |
| `outline <id>` | Headings and interactive elements, one line each |
| `find <id> <text>` | Matching block ids plus context; literal by default, `--regex` opt-in |
| `locate <id> --role r [--name n]` | Resolve intent to a block id; exact first, ambiguity returns candidates |
| `act <id> --role r --name n --action v` | Click/fill/select/press/upload by intent, with ambiguity refusal |
| `forms <id>` | Form boundaries, fields, validation, submit controls, missing required values |
| `monitor <id> --until-*` | Bounded local polling until a text/block/URL/title change; returns only changes |
| `collect <url>...` | Multi-URL research with concurrency, provenance, and dedupe |
| `diagnose <id>` | URL, status, DOM readiness, console errors, and resource timing |
| `approvals list\|show\|approve\|reject\|drop` | Human approval records bound to a session, action, and target |
| `memory list\|show\|learn\|forget\|stats` | Optional local-only site knowledge |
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
| `gauge` | Thermal state: sessions, queue depth, daemon RSS and physical footprint, ember bytes, what temper would refuse |
| `fetch <url> --to <path>` | Deliberate download; records SHA-256 in Ash, refuses overwrite without `--force` |
| `flame <id> [--recheck]` | DNS/connect/TLS/TTFB/DOM/text phase timings as JSON |
| `watch <id>` | Read-only terminal view; with `--until-*`, bounded condition monitoring |
| `run <script.btl>` | Deterministic batch script with variables, assertions, conditionals, includes, retries |
| `mcp` | Model Context Protocol server over stdio (browser, semantic, research, diagnostic, memory tools) |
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
| `approvals/` | Human approval requests and decisions, one JSON file each |
| `memory/` | Optional local-only site knowledge, one file per host |
| `ash.jsonl` | Audit trail: navigations, actions, sparks, fetches, solder, quench/thaw, temper, approvals, memory |

The idle watchdog tears down every session and exits after `damper_seconds` (default 600)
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
  "approval_actions": [],
  "approval_keywords": [],
  "approval_ttl_seconds": 120,
  "memory_enabled": false,
  "memory_max_entries": 256,
  "memory_ttl_seconds": 2592000,
  "memory_max_bytes": 4194304,
  "diagnostics_hook": true,
  "verbs": {}
}
```

`bt tune set` parses JSON scalars, so `true`, `900`, and `markdown` do the obvious thing;
anything else is a string. Per-verb defaults use dotted keys such as
`bt tune set verbs.ignite.private true`. `default_nozzle` names the identity
`ignite`/`read` use when `--nozzle` is omitted.

`approval_actions` names action names (`click`, `fill`, `select`, `press`,
`upload`) that always require human approval; `--require-approval` is the
explicit per-call trigger. `approval_keywords` is an optional best-effort list
matched against a semantic target's accessible name for `act`; do not treat it
as a security boundary on its own. `memory_enabled` defaults to `false` and gates
learning and memory fallback. `diagnostics_hook` defaults to `true` and installs
a small main-frame script that records capped console errors; set it to `false`
to remove that instrumentation.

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

## Semantic interaction and forms

`read` now carries best-effort accessibility and form metadata on each block:
`description`, `label`, `placeholder`, `input_type`, `required`, `disabled`,
`checked`, `selected`, `expanded`, `pressed`, `readonly`, `sensitive`, `form`,
`submit`, `validity`, `validation_message`, `filled`, `missing`, and `modal`.
Native HTML state and the ARIA attributes the DOM exposes are used; WebKit's
full accessibility tree is not part of its public web-content API, so an absent
key means "the DOM did not say", not "proven false". Blocks without state keep
their existing wire shape. Stable `bN` ids remain the canonical refs.

`bt locate <id> --role button --name "Sign in"` resolves intent to a block id.
Matching is exact after whitespace and case normalization. If several elements
qualify the result is `ambiguous: true` with candidates, and `act` refuses
the click. `--fuzzy` is explicit and labels matches with a score; near misses
are disclosed but never actionable. `--nth N` is the intentional disambiguator.
Roles normalize (`textfield`/`searchbox` → `textbox`, `combobox`/`listbox` →
`select`, `switch` → `checkbox`). Every `act` re-extracts the live document, so
a target is re-resolved after navigation instead of trusting a stale id.

```bash
bt locate 4f2a --role button --name "Sign in"
bt act 4f2a --role textbox --name "Email" --action fill --value me@example.com
bt act 4f2a --role button --name "Log in" --action click
```

`bt forms <id>` groups controls by their `<form>` boundary and reports field
names, labels, input types, required/disabled state, current validation, submit
controls, and missing required values. Field values are never included, so a
password or token cannot leak through form inspection. `fill` on a field the
page exposes as secret returns `sensitive: true`; its text is omitted from Ash
and redacted from normal output. A password field's beam `value` is `""`.

## Monitoring and research

`bt monitor <id> --until-text "Order confirmed" --timeout 60s` polls the live
DOM locally until one condition is met or the bounded timeout expires. Conditions
are `--until-text`, `--until-gone`, `--until-changed bN`, `--until-url`,
`--until-title`, and `--until-any-change`. `--until-gone` only fires after the
text existed in the baseline and then disappeared. Polling defaults to 500 ms with a
100 ms floor and a hard `--max-polls` cap; it never starts a background service.
The response is `ok: true` with `met`, `reason`, `elapsed_ms`, `polls`, and only
the final changed blocks/diff. A timeout is exit 2 with the same observation
fields and `reason: "timeout"`. `bt watch --until-*` is the same operation with
the existing viewer name; `bt watch <id>` alone still paints the terminal beam.

`bt collect <url>...` opens explicit URLs (never a search engine) with bounded
concurrency (1–8, capped by `max_concurrency`) and returns structured text with
provenance. Each full result reports `url`, `final_url`, `status`, `http_status`,
`title`, `content_hash`, `text`, `blocks`, `elapsed_ms`, and either an error or a
`duplicate_of` pointer. Cross-page duplicates keep their own origin and are
excluded from `results`; failures are listed separately, so a partial run still
returns the pages that worked. The top-level `pages`, `duplicates`, and `failures`
lists are lightweight summaries, so a large run does not repeat every block three
times. Sessions are snuffed after extraction unless `--keep` is passed.
`--from file` reads one URL per line.

```bash
bt monitor 4f2a --until-text "Order confirmed" --timeout 60s
bt collect https://a.example https://b.example --concurrency 2
bt collect --from urls.txt --max-chars 50000 --json
```

## Diagnostics

`bt diagnose <id>` combines the native session state with one bounded page
snapshot: URL, title, main-document HTTP status, loading state, last navigation
source and failure, DOM `ready_state`, content type, stamped block count,
console errors/warnings, Performance Resource Timing entries, and the last
navigation timing. It is deliberately not a DevTools network inspector: WebKit
does not expose request or response bodies, and Resource Timing is not a complete
resource-failure list. The response says so in `limitations`. Console capture
starts at document start when `diagnostics_hook` is enabled; the hook stores a
capped 40-entry ring buffer and never records page content or headers.

## Human approval

Sensitive operations can pause for a person. `bt act ... --require-approval`
(or `approval_actions` in config) creates an approval bound to the exact session,
action, resolved block, and accessible name, with a TTL (`approval_ttl_seconds`,
default 120 s). The daemon returns `approval_required` and does not act. A person
runs `bt approvals approve <id>`; the agent retries with `--approval <id>`. The
approval is consumed once, after which reuse fails with `approval_invalid`.
Expired, rejected, mismatched, or consumed records are all refused and recorded
in Ash. Existing `click`/`fill`/`select`/`press`/`upload` accept the same flags.
Agents can request and present an approval; they cannot approve one through MCP.

```bash
bt act 4f2a --role button --name "Delete account" --action click --require-approval --reason "user asked"
bt approvals list
bt approvals approve 5f3c9a2e7b1d4c60
bt act 4f2a --role button --name "Delete account" --action click --approval 5f3c9a2e7b1d4c60
```

## Local site memory

`memory` is optional, local-only, and off by default (`bt tune set memory_enabled
true`). `bt memory learn <id>` records non-secret structure: interactive roles and
accessible names, sanitized link paths (query/fragment/userinfo stripped), form
boundaries, and field metadata. Values, cookies, headers, and credentials are
never stored. Files live under `~/.blowtorch/memory`, one per host keyed by a
digest, bounded by `memory_max_entries`, `memory_max_bytes`, and TTL.
`bt memory list|show|forget|stats` inspects and deletes it. `bt act ... --memory`
may use a remembered name only after re-resolving that name against the live page;
a stale structure can suggest, but it can never click on its own.

## Spark, Solder, Fume

`bt spark <id> '<expression>'` evaluates one expression in the live page and
returns `value`, `type`, and `duration_ms`. The wall-clock cap (default 250 ms)
is enforced by racing evaluation; JavaScript already running cannot be
preempted, and cancelling a Swift task does not cancel JavaScript execution in
WebKit. If timeout or teardown wins, Blowtorch releases the session references
it controls as soon as the Spark race returns; the in-flight evaluation may
retain its `WKWebView` until WebKit completes it. Network entry points (`fetch`,
XHR, WebSocket, `sendBeacon`) are blocked unless `--allow-net`. Every spark
appends a line to `ash.jsonl`.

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
/ thaw, and temper breaches. v1.1 also records approval requests, decisions, and
consumption, memory learning, monitor outcomes, and collection summaries. `bt ash tail [--follow]` prints events, `bt ash
stats` totals requests, bytes, blocked trackers, and sparks, and `bt ash replay
<session> [--dry] --nozzle name` re-runs a session's action list against a fresh
identity. Replay stops at the first failure and reports the step number. Semantic
`act` steps are replayed through their recorded role/name locator; a redacted
secret fill has no value to replay and is skipped.

## Temper, Quench, Refractory

`--rss/--cpu/--wall` attach ceilings to a session. The daemon checks them at
command boundaries and fails with exit 4 (`temper_ceiling`) instead of pushing the
machine into swap. RSS and CPU limits apply to the daemon process, not an individual
session. RSS and physical footprint are distinct measurements; WebKit child-process
memory and shared-memory attribution are unavailable, so no browser-workload total
is inferred. `bt gauge` reports daemon-wide values and leaves unavailable attribution
as null. `bt quench <id> --as name` freezes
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
person can see what the torch is aimed at. With any `--until-*` flag it switches
to the bounded condition monitor described above and prints one JSON/NDJSON
result instead of repainting.

## Batch scripts and MCP

`bt run session.btl` executes a deterministic, line-oriented script. `@nozzle`,
`@temper`, and `@preheat` set defaults; `@set`, `@capture`, `@session`, and `@use`
manage variables and named sessions; `@if` / `@else` / `@end` branch on `ok`,
`failed`, text, URL, title, status, or a variable; `@retry N delay=1s` retries
the next command on transient failures; `@on-failure continue|stop` chooses how
failures flow; `@fail` stops explicitly; and `@include file.btl` reuses fragments
with cycle and depth checks. `$name` and `${name}` interpolate variables. Assertions
are command lines: `assert text`, `assert no-text`, `assert url`, `assert title`,
`assert status`, `assert blocks`, `assert field`, `assert nonempty`, `assert resolved`,
`assert ambiguous`, `assert ok`, and `assert failed`. They inspect the previous
command's response and never touch the network themselves. This is not a general programming language and has no
arbitrary code execution.

Every response is one NDJSON object with `line`, `verb`, `line_text`, and `source`,
so `bt run` pipes straight into `jq`. Commands that may carry a secret (`fill`,
`act`, `spark`, `storage`, `cookies`) report `line_text_redacted` instead of
echoing their source line or value. The first unexpected failure stops the run
with that command's exit code and line number; a failed assertion exits 2 with
`assertion_failed`.

```
# find the cheapest fare, then stop
@nozzle travel
@temper rss=96mb wall=20s
ignite https://flights.example/search
read --format outline
assert text "Flights"
@set result b41
click $result
wait-for "Results"
read --grep CNY
@capture fare text
assert nonempty fare
snuff
```

`bt mcp` speaks Model Context Protocol over stdio. It exposes the existing
browser tools plus `locate`, `act`, `forms`, `monitor`, `collect`, `diagnose`, and
`memory` as JSON-schema tools — one process, no HTTP, no port allocation. `look`
returns the screenshot as native MCP image content alongside its metadata. Every
tool still goes through the same socket and daemon. There is no MCP tool to
approve or reject a request; an agent may request one with `requires_approval`
and later present an approved `approval_id`. File upload and arbitrary
JavaScript remain CLI-only.

## SDKs and the frozen contract

`sdks/python` and `sdks/typescript` are thin typed wrappers over the CLI contract:
spawn `bt --json`, parse one NDJSON object, and return it. They add no behaviour
of their own, and gained typed helpers for `locate`, `act`, `forms`, `monitor`,
`collect`, `diagnose`, `memory`, and approval inspection/decisions.

As of 1.0 the NDJSON schema, the exit-code table, and the verb set are semver-
guaranteed: fields, `ok` semantics, and exit codes do not change inside a major
version. New fields and verbs may be added. v1.1 adds the verbs and fields above
without changing any v1.0 meaning.

## Blocklist

`scripts/update-blocklist.sh` downloads EasyList and EasyPrivacy, keeps the simple
`||host^` rules, and commits the raw-DEFLATE artifact at
`Sources/BlowtorchCore/Resources/Blocker/blocker.deflate`. A normal build needs no Rust
and no network; WebKit compiles the list once and caches it by content hash.

## Distribution

Blowtorch 1.1.0 supports macOS 14 Sonoma or newer on Apple Silicon (`arm64`) only.
Intel Macs and `x86_64` artifacts are not supported.

Release artifacts are published only through GitHub Releases. Download
`Blowtorch-<version>.dmg` or the ZIP alternative from the release page and verify
its SHA-256 against `SHA256SUMS.txt`.

### Installation

1. Open the downloaded DMG and double-click `install.sh`. Terminal opens and runs
   it: `blowtorchd.app` is installed into `~/Library/Application Support/Blowtorch/`
   and `bt` into `/usr/local/bin`, asking for the administrator password only when
   that directory needs one. `install.sh --user` puts `bt` into `~/.local/bin`
   without sudo; `--bin-dir DIR` and `--app-dir DIR` override either destination.
   The script stops a running daemon, replaces a previous install, and verifies the
   binaries before it finishes.
2. Manual alternative: copy `blowtorchd.app` into `~/Library/Application
   Support/Blowtorch/` (create the `Blowtorch` folder if needed) and `bt` into a
   directory on `PATH`, such as `/usr/local/bin`. The daemon app stays in
   Application Support instead of appearing in `Applications`.

This personal/open-source build is ad-hoc signed and is not notarized. An app copied
by hand may show an “Apple could not verify this app is free of malware” or similar
Privacy & Security warning. In System Settings → Privacy & Security, find Blowtorch
and choose **Open Anyway**, then confirm the prompt. The application will remain
blocked again only if the quarantine flag is restored or a different unnotarized copy
is used; installing through `install.sh` copies without the quarantine flag and
normally needs no approval.

Do not disable Gatekeeper globally. Gatekeeper may report `spctl` rejection for this
ad-hoc signed, unnotarized application; that result is expected and is not a substitute
for manual release testing.

`bt` starts `blowtorchd` on demand. Runtime state is stored under `~/.blowtorch`
unless `BLOWTORCH_HOME` is set. The daemon is an accessory app with no menu or dock
presence.

### Local packaging

```bash
./scripts/package.sh
```

The script requires an arm64 macOS build environment and produces:

- `dist/Blowtorch-<version>.dmg`
- `dist/Blowtorch-<version>.dmg.sha256`

The app, daemon, and CLI are arm64-only and ad-hoc signed. No Apple account,
certificate, notarization credential, or Homebrew setup is required.

## Calibration

`bt calibrate` measures what it can from inside the daemon — RSS, physical footprint,
resident binary size, socket mode, blocklist state, and the newest warm page timing —
and the client adds the command round-trip. Budgets come from
[ROADMAP.md](ROADMAP.md#design-constraints).

Final cold-start memory profile, 2026-12-14, arm64 macOS 27.2.1, Swift 6.4,
WebKit 22625.2.8.11.9. The repeated local trials used fresh `BLOWTORCH_HOME`
directories, the debug daemon build, and local mock HTML. RSS and physical
footprint are separate process-wide macOS metrics; WebKit child RSS was unavailable.
Values are MiB (1 MiB = 1,048,576 bytes).

| Scenario | Trial 1 RSS / footprint | Trial 2 RSS / footprint | Trial 3 RSS / footprint |
|---|---:|---:|---|
| Fresh daemon, zero sessions | 57.94 / 8.55 MiB | 57.95 / 8.56 MiB | 57.98 / 8.61 MiB |
| One session after navigation | 106.54 / 40.85 MiB | 86.28 / 20.41 MiB | 86.08 / 20.21 MiB |
| Immediately after `snuff --all` | 107.62 / 41.08 MiB | 87.37 / 20.56 MiB | 87.20 / 20.33 MiB |
| 2 s after teardown | 107.70 / 41.10 MiB | 87.42 / 20.59 MiB | 87.32 / 20.45 MiB |
| 10 s after teardown | 107.35 / 40.78 MiB | 87.17 / 20.34 MiB | 87.04 / 20.18 MiB |
| 60 s after teardown | 97.68 / 30.05 MiB | 87.20 / 19.52 MiB | 87.09 / 19.41 MiB |

Trial 1 was an outlier with about 20 MiB more footprint than trials 2–3 both
before and after navigation. It remained an elevated outlier at 2 and 10 seconds,
then decreased by about 10 MiB RSS and 11 MiB footprint at 60 seconds. Trials 2–3
changed little in RSS and footprint from 2 through 60 seconds after teardown.
These process-wide decreases are observable reclamation or cache/workload changes,
not proof of a session-attributed allocation being reclaimed.

Repeated local lifecycle profiling showed no continuing session accumulation:
fresh daemon 58.06 MiB RSS / 8.86 MiB footprint; after 1 cycle 87.81 / 21.38 MiB;
5 cycles 88.05 / 21.28 MiB; 10 cycles 88.22 / 21.36 MiB; 20 cycles 88.34 / 21.44 MiB.
All post-cycle measurements had zero live sessions. This pattern plateaus after the
first WebKit initialization rather than increasing with every cycle.

The session dictionary and order remove the page, and `TorchSession.teardown()`
cancels tasks, detaches the continuation, stops loading, clears navigation/UI
delegates and user scripts/content rules, removes the view, and closes the
off-screen window. No retained `WKWebView`, delegate, continuation, timer, or
session reference was found in these paths. No application-owned accumulation or
supported framework resource force-release bug was confirmed.

The fresh-daemon target of 20 MB RSS remains unmet. A paired debug-build startup
experiment measured 59.44–59.66 MiB RSS /
9.88–9.94 MiB footprint with eager `ContentRuleStore` initialization and 58.02–58.22 MiB /
8.69–8.80 MiB after making it lazy: a reduction of roughly 1.4 MiB RSS and
1.1–1.2 MiB footprint. This is a modest improvement, not target attainment.
The profile does not isolate application-controlled overhead from mapped
framework memory. WebKit XPC children are not reliably attributable to this
daemon, and shared memory cannot be safely deduplicated here; missing child
measurements do not mean zero memory. Do not sum child RSS into physical
footprint or claim session-attributed reclamation.

An idle `vmmap` snapshot measured 8.66 MiB physical footprint and showed
resident framework mappings even with no sessions: JavaScriptCore 29.4 MiB,
WebKit 18.1 MiB, and WebCore 43.2 MiB. These per-mapping resident figures
include shared system pages and cannot be summed into unique physical
consumption; they support a framework contribution to RSS, not an estimate of
reclaimable memory.

The final release build measured a 3,139,624-byte `blowtorchd` executable
(2.99 MiB; ≤8 MB budget) and 286 ms to first text on the first local mock
navigation (≤400 ms budget). Five warm-daemon `calibrate` command samples were
1–2 ms, but one first-command sample was 168 ms and failed its 120 ms budget.
Five `bt ps` calls against the already-resident idle daemon completed below the
timer's 10 ms display resolution. Absent-daemon startup plus the first command
varied from 120 to 810 ms in the recorded trials; startup latency is therefore
not consistently within the 120 ms target. These are local measurements, not
hosted CI results.

## Tests

```bash
swift test
cargo test --manifest-path rust/Cargo.toml
```

v1.1 adds protocol tests for config, paths, error codes, script variables,
conditions, and assertions; core tests for semantic matching, ambiguity, form
summaries, monitor conditions, collection dedupe, approvals, memory, and
backward-compatible beam decoding; WebKit-backed daemon tests for locate/act,
forms, secret redaction, monitoring, diagnostics, approvals, memory, and
collection; and CLI tests for parsing, help, completions, and MCP mappings.
Latest local totals: Protocol 26, Core 122, BTCli 43; 0 failures (191 total).

`.github/workflows/ci.yml` runs Swift build/tests, Rust tests, Python SDK
compile/package checks, and the TypeScript SDK build. The latest available hosted
workflow runs predate these fixes and failed during `swift build` because the
compiler could not type-check the long `BeamDocument.semanticHash` expression.
That expression is now split into typed components and passes locally; hosted CI
for this unpushed branch has not been verified.
