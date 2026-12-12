# Blowtorch

A headless-first, very lightweight browser that agents drive from a CLI.

> **Status: pre-alpha, pivoting.** This repository is the Dormouse codebase (a macOS
> SwiftUI WebKit browser, v1.4.5) forked on 2026-12-12 and renamed. The direction is
> defined by **[ROADMAP.md](ROADMAP.md)**: keep the engine work that made Dormouse fast,
> drop the window, and expose pages to agents through a `bt` CLI speaking one JSON
> contract. The sections below describe the inherited GUI application, which is the
> reference implementation of the engine layer and is still buildable today.

---

## Inherited application (Dormouse, v1.4.5)

A speed-focused WebKit browser for **macOS**. SwiftUI chrome, `WKWebView` for pages, and dormant background tabs that stay loaded so switching back is the same page.

The page renderer is Apple's system WebKit, the same engine used by Safari. Blowtorch is built around latency: hosts are resolved before you commit a navigation, new tabs are staged in memory, idle background pages stay loaded and are suspended, incremental rendering is enabled, and native content rules block ads and trackers before they load. This app configures WebKit through its public API; it does not replace or modify Apple's framework.

## Features

- **Tabs** — top bar or a vertical sidebar, split view with two live panes, private tabs, and reopen closed tabs. Links open beside their opener (Chromium-style), and closing the last tab closes its window while the app keeps running. Background tabs keep their `WKWebView`, scroll position, and back-forward list.
- **Session restore** — the tabs and windows from your last session come back in order, with the selected tab and split panes. Only metadata is restored at launch; a page's `WKWebView` is created when you switch to that tab. Private tabs are never saved.
- **Omnibox** — resolves a typed address to a URL, otherwise searches with Google, Bing, DuckDuckGo, or Startpage. Suggestions use local browsing history.
- **History** — searchable, persistent local history, capped at 10,000 pages. Private tabs are never recorded.
- **Bookmarks** — add or remove the active page with the Safari-style star or ⌘D, with a searchable persistent favorites grid. Cards render lazily with text/vector icons only; they do not create WebViews or page thumbnails.
- **Downloads** — native WebKit downloads with progress, cancel, open/reveal, and a searchable downloads list. Files are stored in the user's Downloads folder.
- **Find and zoom** — in-page find with ⌘F/⌘G, plus per-tab zoom.
- **Settings** — search engine and tab layout on General; host pre-resolution, background-tab unloading, video autoplay, ad blocking status, and history clearing on Performance; a searchable shortcut reference on Shortcuts.

## Architecture

```
Blowtorch/                 SwiftUI app
├── App/                  Entry, app state, menu commands, settings, preferences
├── Browser/              Tab manager, WKWebView hosts, split view, start page, session restore, history and downloads
├── Chrome/               Tab bar, location bar, find bar, history/download panels, favicons
├── Engine/               WKWebView configuration + content-rule install
└── Resources/            Bundled blocklist and start page (`StartPage/index.html`)

rust/                     Build-time compiler (not linked into the app)
├── src/filter/           EasyList host rules → WebKit content-rule JSON
└── src/bin/              compile_blocklist command

scripts/                  Blocklist refresh script
```

### Background tabs

Every tab keeps its `WKWebView`. Switching back is the same page, including scroll position and the back-forward list. Hidden pages are removed from the window and stay loaded; an idle page is suspended, so its timers pause until you return. Playing media and a page that is still loading keep running. A new tab you leave behind releases its web process. To bound memory in a large session, at most twelve background pages stay resident: pages you have not touched for longest are suspended, snapshotted, and released, and switching back restores them. Optional unloading in Settings → Performance releases background pages when resource use matters more than keeping every page resident.

When macOS reports memory pressure, the browser sheds before the Mac swaps: the resident budget drops to a few pages, idle pages are released with their snapshots, and the reusable favicon and pre-resolution caches are purged. A critical event also drops the oldest interaction snapshots. When pressure clears the normal budget returns, but pages already released still restore on selection, so a warning never triggers a burst of reloads.

Unloading background tabs is off by default. Turn it on in Settings → Performance to release background pages; recently unloaded pages restore their scroll position and back-forward list when reopened. Turning it off keeps future pages resident within the normal budget. Tabs already unloaded still wait until you show them, so changing the setting does not reload a whole session at once.

### History

History is saved locally in the app's Application Support directory and is capped at 10,000 pages. Private tabs are excluded. Use "Clear History…" in Settings → Performance to erase it.

### Session restore

The tab strip, split panes, and window count are written to `Application Support/Blowtorch/Browser/session.json` when tabs change and flushed on quit. On launch the app reads that metadata only: background tabs stay as lightweight tab records, and their `WKWebView` is created the first time the tab is shown. That keeps cold start and memory the same as opening a single tab. Private tabs are dropped, and a window that only held a fresh start page is not saved.

### Downloads

WebKit handles downloads and writes files to the user's Downloads folder. The Downloads page (⌘J) tracks progress and completed files across launches; clearing its list does not delete downloaded files.

### Ad blocking

`scripts/update-blocklist.sh` downloads EasyList and EasyPrivacy and keeps the 45,000 highest-value simple `||host^` network rules, plus the exceptions that cover those hosts. The total stays at or under 50,000 rules, which is what WebKit will compile. Cosmetic filters are left out: they run during style resolution on every page and do not stop the download. The result is committed as raw DEFLATE at `Blowtorch/Resources/Blocker/blocker.deflate` (~400 KB instead of ~10 MB) and decoded in-process for WebKit's one-time compile. The content hash is taken over the decoded bytes, so the identifier WebKit caches against is unchanged.

The bundled list is ready for WebKit: the list compiler scopes plain host blocks to non-media requests, so the browser does not rewrite thousands of rules at launch. On a cache miss the app passes that JSON to `WKContentRuleListStore`; later launches reuse WebKit's compiled cache, keyed by a content hash and file stamp. Blocking is a content rule list, not a page script. Turn it off in Settings → Performance.

A normal Xcode build does not need Rust or a network connection. Rust is only for refreshing the list and for `cargo test`.

## Requirements

- macOS 14+
- Xcode 15.3+ (Swift 5.10)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), only when regenerating the project after editing `project.yml`
- Rust toolchain, only when refreshing the blocklist or running compiler tests
- An Apple Developer account with a **Developer ID Application** certificate, only for signed and notarized distribution

## Build

Build and run entirely from Xcode:

1. Open `Blowtorch.xcodeproj` in Xcode.
2. Select the **Blowtorch** scheme and the **My Mac** destination.
3. Press **⌘R** (Product → Run).

The checked-in `Blowtorch.xcodeproj` is generated from `project.yml` and is what you open. If you change `project.yml` — sources, targets, settings, or entitlements — regenerate the project with `xcodegen generate` and reopen it. There is no separate CLI build step.

### Refresh the blocklist

```bash
./scripts/update-blocklist.sh
```

This is a maintenance script, not part of the app build. It downloads EasyList, compiles it with the Rust tool, and rewrites `Blowtorch/Resources/Blocker/blocker.deflate`. Commit the updated artifact.

### Tests

Swift unit tests cover local persistence — history normalization and ranking, bookmarks, downloads, and session snapshots. They exercise model code with temporary files and do not create web views.

```bash
xcodebuild test -project Blowtorch.xcodeproj -scheme Blowtorch -destination 'platform=macOS'
```

The Rust rule compiler keeps its own tests:

```bash
cargo test --manifest-path rust/Cargo.toml
```

`.github/workflows/ci.yml` runs both on a macOS runner. `xcodegen generate` is part of the workflow, and it fails if `MARKETING_VERSION` no longer matches the released version.

## Distribution

App Sandbox and Hardened Runtime are enabled for every build. Signing, notarization, and packaging need an Apple Developer account; **this repository contains no team ID or credentials**.

Before distributing, provide:

1. Your 10-character **Apple Developer Team ID** — set `DEVELOPMENT_TEAM` in [project.yml](project.yml), or pass `BLOWTORCH_TEAM_ID=…` to the packaging script.
2. A **Developer ID Application** certificate in your login keychain.
3. Notary credentials, stored once:
   ```bash
   xcrun notarytool store-credentials "blowtorch-notary" \
     --apple-id "you@example.com" \
     --team-id "ABCDE12345" \
     --password "app-specific-password"
   ```
   (Use an app-specific password from appleid.apple.com.)

Then:

```bash
BLOWTORCH_TEAM_ID=ABCDE12345 ./scripts/package.sh
./scripts/notarize.sh dist/Blowtorch-<version>.dmg
```

`package.sh` archives with Developer ID signing, verifies the signature and Hardened Runtime, and writes `dist/Blowtorch-<version>.dmg`. `notarize.sh` submits the disk image, waits for Apple, staples the ticket, and validates it with `spctl`. Both scripts stop with instructions when the team ID or credentials are missing. If you distribute a zip instead of a DMG, notarize and staple the `.app` before zipping.

## Shortcuts

The same catalog appears in Settings → Shortcuts, where it can be filtered.

### Tabs

| Key | Action |
|-----|--------|
| ⌘T | New Tab |
| ⌘⇧N | New Private Tab |
| ⌘W | Close Tab |
| ⌘⇧W | Close Window |
| ⌘⇧T | Reopen Closed Tab |
| ⌘⇧] / ⌘⇧[ | Next / Previous Tab |
| ⌃Tab / ⌃⇧Tab | Next / Previous Tab |
| ⌘⌥→ / ⌘⌥← | Next / Previous Tab |
| ⌘1 … ⌘8 | Jump to Tab 1–8 |
| ⌘9 | Jump to Last Tab |
| ⌘-click link | Open Link in New Tab (background, beside the opener) |
| ⌘⇧-click link | Open Link in New Tab and Switch |
| Middle-click link | Open Link in New Tab (background) |
| Middle-click tab | Close Tab |

### Navigation

| Key | Action |
|-----|--------|
| ⌘L | Focus Omnibox |
| ⌘K / ⌘E | Focus Omnibox |
| ⌘R | Reload |
| ⌘⇧R | Hard Reload |
| ⌘. | Stop Loading |
| ⌘[ / ⌘] | Back / Forward |
| ⌘F | Find in Page |
| ⌘G / ⌘⇧G | Find Next / Previous |
| ⌘Y | History |
| ⌘J | Downloads |
| ⌘D | Add/Remove Bookmark |
| ⌘⌥B | Bookmark Manager |
| ⌘P | Print |
| ⌘⇧C | Copy Current URL |

### View

| Key | Action |
|-----|--------|
| ⌘+ / ⌘- | Zoom In / Out |
| ⌘0 | Actual Size |
| ⌘⇧S | Toggle Split View |
| ⌘⇧B | Toggle Vertical Tabs |
| ⌘, | Settings |

## Performance

Blowtorch is tuned for speed rather than parity with Safari. The renderer is Apple's system WebKit and cannot be changed, so the app removes latency around it:

- **Pre-resolved hosts.** Typing a host or hovering a link warms the macOS resolver cache before you press return, so the navigation starts its TCP/TLS handshake without waiting on DNS. Only names are resolved; no page is fetched early. Turn it off in Settings → Performance.
- **Instant new tabs.** The start page is rendered once and staged on disk; an unchanged tab does no file read, no render, and no rewrite before it loads.
- **Dormant background pages.** Hidden tabs keep their `WKWebView`. Idle pages are suspended while they are out of the window, and switching back shows that same page. Playing media and in-flight loads keep running. A leftover new tab releases its process. A resident budget releases the least-recently-used pages beyond twelve; memory pressure lowers that budget and purges reusable caches, optional unloading releases more, so a large idle session never holds a process for every tab.
- **Incremental rendering and native blocking.** Frames paint as they arrive, and ad/tracker requests are dropped in WebKit's network stack before they cost a download.

Actual page-load speed still depends on the Mac, network, WebKit version, and page. Compare repeated-run medians on the same Mac and cache state rather than treating configuration as a measured guarantee. Private tabs use an in-memory cookie store and are excluded from persistent history.
