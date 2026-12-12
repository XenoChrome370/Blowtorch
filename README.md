# Blowtorch

A headless-first, very lightweight browser that agents drive from a CLI.

Blowtorch keeps the WebKit engine work that made Dormouse fast — one process pool,
native content-rule blocking, pre-resolved hosts — and drops the window. Pages load in
off-screen `WKWebView`s inside a resident daemon, and a thin `bt` client opens, lists,
and tears them down over a Unix socket. See [ROADMAP.md](ROADMAP.md) for the full design.

> **Status: Phase 0 (v0.1, “Strike”).** The Xcode application is gone. The repository is
> a SwiftPM package with four targets, the engine files moved into `BlowtorchCore`, and
> the daemon/CLI contract described below is working. Beam extraction starts in Phase 1.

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
  blowtorchd/          resident daemon executable
  bt/                  CLI executable (never links WebKit)
Tests/
  BlowtorchProtocolTests/
  BlowtorchCoreTests/
  BTCliTests/
rust/                  build-time EasyList → WebKit content-rule compiler
scripts/               bundle, sign, notarize, blocklist refresh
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
bt ps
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

## Daemon and files

Everything lives under `~/.blowtorch` (override with `BLOWTORCH_HOME`):

| Path | Purpose |
|---|---|
| `run/torch.sock` | NDJSON socket, mode `0600`, same-uid peers only |
| `run/torch.lock` | Per-uid `flock`; one daemon at a time |
| `config.json` | Tune values, mode `0600` |
| `blowtorchd.log` | Diagnostics; `bt logs` reads it |
| `cache/` | WebKit's compiled content-rule cache |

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
  "verbs": {}
}
```

`bt tune set` parses JSON scalars, so `true`, `900`, and `markdown` do the obvious thing;
anything else is a string. Per-verb defaults use dotted keys such as
`bt tune set verbs.ignite.private true`.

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
