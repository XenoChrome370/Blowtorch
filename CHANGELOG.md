# Changelog

## 1.1.0 — Agent intelligence

### Distribution

- macOS 14 Sonoma or newer on Apple Silicon (`arm64`) only.
- Distributed through GitHub Releases as an ad-hoc signed DMG and ZIP.
- The DMG and ZIP include `install.sh`: double-click it on the mounted image to
  install `blowtorchd.app` into `~/Library/Application Support/Blowtorch/` and
  `bt` onto `PATH`; `--user` installs into `~/.local/bin` without sudo.
- Intel Macs and `x86_64` artifacts are not supported.
- The app is not notarized; macOS may require approval through
  System Settings → Privacy & Security → Open Anyway.

Additive changes only. The v1.0 NDJSON schema, field meanings, stable block ids,
session identities, MCP tools, SDK calls, and exit codes keep working.

### Semantic interaction

- `read` blocks now carry best-effort accessibility and form metadata:
  description, label, placeholder, input type, required/disabled/checked/
  selected/expanded/pressed/read-only state, sensitivity, form membership,
  submit flag, validity, validation message, filled/missing, and modal state.
- `bt locate <session> --role ... --name ...` resolves intent to a block id.
  Exact normalized matches win; ambiguity returns candidates; `--fuzzy` is
  explicit and labelled; `--nth` disambiguates intentionally.
- `bt act <session> --role ... --name ... --action click|fill|select|press|upload`
  acts on the resolved block. It refuses ambiguous targets and re-resolves the
  live page on every call.

### Forms

- `bt forms <session>` groups fields by form boundary and reports labels, types,
  required/disabled state, validity, submit controls, and missing required
  values. Field values are never included.
- Fills into fields the page exposes as secret return `sensitive: true` and are
  redacted from Ash and normal output.

### Monitoring and research

- `bt monitor <session> --until-text|--until-gone|--until-changed|--until-url|
  --until-title|--until-any-change` polls the live DOM locally under a bounded
  timeout and poll cap, returns only meaningful changes, and never starts a
  background service. `bt watch --until-*` uses the same operation.
- `bt collect <url>...` opens explicit URLs with bounded concurrency, per-page
  provenance, cross-page deduplication, partial-failure reporting, bounded
  blocks/text, and automatic session cleanup unless `--keep`.

### Diagnostics

- `bt diagnose <session>` reports URL, title, HTTP status, loading state,
  navigation state, DOM readiness, console warnings/errors, Performance Resource
  Timing, extraction state, and explicit WebKit limitations. It does not claim
  request/response body capture.

### Safety and memory

- `bt approvals list|show|approve|reject|drop` implements human approval records
  bound to a session, action, and resolved target. Records expire, are consumed
  once, and are recorded in Ash. `--require-approval` on `act`, `click`, `fill`,
  `select`, `press`, and `upload` requests one; `--approval <id>` consumes one.
- `bt memory list|show|learn|forget|stats` provides optional local-only site
  knowledge, off by default, bounded by entries, bytes, and TTL, separated by
  host, and free of values/credentials. Remembered targets are always validated
  against the live page before use.

### Automation

- `.btl` gained variables (`@set`, `$name`), captures (`@capture`), assertions
  (`assert ...`), conditionals (`@if`/`@else`/`@end`), named sessions
  (`@session`/`@use`), includes (`@include`, depth- and cycle-checked), retries
  (`@retry N delay=...`), failure modes (`@on-failure continue|stop`, `@fail`),
  and source/line provenance in NDJSON output.
- Existing scripts continue to run unchanged.

### Integration

- MCP exposes `locate`, `act`, `forms`, `monitor`, `collect`, `diagnose`, and
  `memory` alongside the existing tools. There is no MCP tool to approve or reject
  a request; an agent can request one via `act` and present an approved id.
- Python and TypeScript SDKs gained typed helpers for the new verbs.
- Help, completions, README, ROADMAP, and SDK docs updated.

### Performance (measured, not claimed)

- Resident daemon binary: 3.09 MB (budget 8 MB).
- Cold command round-trip: 5–67 ms (budget 120 ms).
- Warm page open to first text: 54 ms after a warm-up (budget 400 ms); the first
  page after daemon start measured 155–272 ms, also inside the budget.
- Idle daemon RSS: 62–85 MB across runs (budget 20 MB) — still misses because
  WebKit's own resident frameworks dominate the process. The optional diagnostics
  hook did not materially change page-open timing (51–55 ms with it disabled).
- Optional stores remain empty unless used; no new runtime dependency, cloud
  service, telemetry, LLM, or Node.js requirement was introduced.
