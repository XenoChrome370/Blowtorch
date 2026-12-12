import AppKit
import Combine
import Foundation
import ObjectiveC
import SwiftUI
import WebKit

enum TabPage: Hashable {
    case web
    case history
    case downloads
    case bookmarks

    var sessionPage: TabSessionPage {
        switch self {
        case .web: return .web
        case .history: return .history
        case .downloads: return .downloads
        case .bookmarks: return .bookmarks
        }
    }

    init(sessionPage: TabSessionPage) {
        switch sessionPage {
        case .web: self = .web
        case .history: self = .history
        case .downloads: self = .downloads
        case .bookmarks: self = .bookmarks
        }
    }
}

struct BrowserTab: Identifiable, Hashable {
    let id: UUID
    var title: String
    var url: URL?
    var isLoading: Bool
    var canGoBack: Bool
    var canGoForward: Bool
    var isPrivate: Bool
    /// The page was released to save memory. Opening the tab brings it back.
    var isSuspended: Bool
    var page: TabPage

    init(
        id: UUID = UUID(),
        title: String = "New Tab",
        url: URL? = nil,
        isLoading: Bool = false,
        canGoBack: Bool = false,
        canGoForward: Bool = false,
        isPrivate: Bool = false,
        isSuspended: Bool = false,
        page: TabPage = .web
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.isLoading = isLoading
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.isPrivate = isPrivate
        self.isSuspended = isSuspended
        self.page = page
    }

    /// Tooltip for the tab chip. Private, loading, and suspended states are
    /// part of the label so the icons can stay decorative.
    var statusHelp: String {
        let base: String
        switch page {
        case .history:
            base = "History"
        case .downloads:
            base = "Downloads"
        case .bookmarks:
            base = "Bookmarks"
        case .web:
            if let host = url?.host, !title.isEmpty {
                base = "\(title) — \(host)"
            } else {
                base = title.isEmpty ? "New Tab" : title
            }
        }
        let named = isPrivate ? "Private · \(base)" : base
        if isSuspended { return "\(named) — loads when opened" }
        if isLoading { return "\(named) — loading" }
        return named
    }
}

/// A tab pulled out of one window, waiting for the next browser window to adopt it.
@MainActor
struct TabWindowHandoff {
    let tab: BrowserTab
    let webView: WKWebView?
    let loadState: TabLoadState?
    let zoom: CGFloat?
    let ruleRevision: Int?
    let suspendedState: Any?
}

@MainActor
enum TabWindowQueue {
    private static var pending: [TabWindowHandoff] = []

    static func enqueue(_ handoff: TabWindowHandoff) {
        pending.append(handoff)
    }

    static func claim() -> TabWindowHandoff? {
        guard !pending.isEmpty else { return nil }
        return pending.removeFirst()
    }
}

@MainActor
final class TabManager: ObservableObject {
    /// Shared strip motion for open/close so keyboard and click paths match.
    static let tabStripAnimation: Animation = .snappy(duration: 0.22)
    /// How long a hidden new tab keeps its web process, and how long the unload
    /// toggle leaves the page you just left alone. Switching back inside this
    /// window does not reload.
    static let warmBackgroundInterval: TimeInterval = 8
    /// Snapshots are smaller than a web process, but they add up. Keep two.
    private static let suspendedStateCap = 2
    /// Background pages kept live while unloading is off. WebKit gives every
    /// live page a content process and a compositor surface, so a large idle
    /// session would hold all of them in memory. Past this many, the pages
    /// shown longest ago are suspended, snapshotted, and released; the pages
    /// you actually use stay resident and switch instantly.
    private static let maxResidentBackgroundPages = 12
    /// Resident budget while the system reports memory pressure. The idle pages
    /// past this are suspended, snapshotted, and released, so a background
    /// session gives memory back before the Mac starts swapping.
    private static let pressuredResidentBackgroundPages = 3
    /// Find-bar clear token. U+FFFC can occur in a page and would be selected instead.
    private static let findClearQuery = "\u{E000}\u{E001}blowtorch-find-clear\u{E002}"

    @Published var tabs: [BrowserTab] = []
    @Published var activeTabID: UUID?
    @Published var isSplitViewEnabled = false
    /// Left/right panes stay put when focus moves. `activeTabID` is the focused one.
    @Published var splitLeftID: UUID?
    @Published var splitRightID: UUID?
    /// Primary pane width fraction when split (0.28…0.72).
    @Published var splitRatio: CGFloat = 0.5
    /// Zoom for tabs that aren't at 100%. Missing means 1 — kept off `BrowserTab` so the strip doesn't redraw.
    @Published private(set) var zoomFactors: [UUID: CGFloat] = [:]
    /// Link target under the pointer. Only the status bubble observes this.
    let status = StatusModel()
    /// The window hosting this strip, set by the browser chrome. Used to close
    /// the window when its last tab closes, the way Chromium does. The app keeps
    /// running afterwards. Weak so a closed window is never retained here.
    weak var hostWindow: NSWindow?
    @Published var useVerticalTabs: Bool {
        didSet { BrowserPreferences.shared.useVerticalTabs = useVerticalTabs }
    }

    /// Strong references to live WKWebViews keyed by tab id.
    private var webViews: [UUID: WKWebView] = [:]
    /// Progress lives off `tabs` so a loading tick does not redraw chrome or web views.
    private var loadStates: [UUID: TabLoadState] = [:]
    private var appliedRuleRevision: [UUID: Int] = [:]
    private var closedTabStack: [ClosedTab] = []
    private let contentRules: ContentRuleStore
    private let sessionStore: TabSessionStore
    private var rulesCancellable: AnyCancellable?
    private var prefsCancellable: AnyCancellable?
    private var titleObservations: [UUID: NSKeyValueObservation] = [:]
    private var urlObservations: [UUID: NSKeyValueObservation] = [:]
    /// Suspends idle pages, releases abandoned new tabs, and unloads when asked.
    private var unloadTask: Task<Void, Never>?
    /// Bumped when the loop is cancelled so a stale loop can't clear the new one.
    private var unloadGeneration = 0
    /// A tab was hidden while a maintenance pass was already running.
    private var unloadPending = false
    /// The next pass may unload idle visited pages. Set only for a critical pressure event.
    private var criticalUnloadPending = false
    /// A pass that detaches hidden web views is already queued.
    private var parkScheduled = false
    /// When a tab last left the screen.
    private var lastVisible: [UUID: Date] = [:]
    /// Lowered while the system is under memory pressure. `nil` means the normal budget.
    private var backgroundBudgetOverride: Int?
    /// Hidden tabs, oldest first. The last entry is the one just left.
    private var leaveOrder: [UUID] = []
    /// Back-forward list and scroll position for an unloaded tab. Capped.
    private var suspendedStates: [UUID: Any] = [:]
    private var suspendedOrder: [UUID] = []
    /// Tabs currently being checked for playing media, so the timer doesn't ask twice.
    private var suspendChecks: Set<UUID> = []
    /// Hidden pages whose process is suspended. The WKWebView is still alive.
    private var processSuspended: Set<UUID> = []
    /// Hidden pages that are playing. They stay out of the suspend pass.
    private var playbackActive: Set<UUID> = []
    /// Offscreen hosts that keep a hidden page in its window during a playback check.
    private var holdingHosts: [ObjectIdentifier: HeldView] = [:]
    /// In-flight playback checks that should release the page when it is quiet.
    private var releaseIfQuiet: Set<UUID> = []
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var lazyLoadCancellable: AnyCancellable?
    private var autoplayCancellable: AnyCancellable?
    /// Find calls are serialized so a clear can't be overwritten by an in-flight search.
    private var findQueue: [(WKWebView, String, Bool, (Bool) -> Void)] = []
    private var findInFlight = false
    /// Persists this window's tabs. Debounced; restoring never creates a page here.
    private var sessionCancellables: Set<AnyCancellable> = []

    private struct ClosedTab {
        let url: URL?
        let title: String
        let isPrivate: Bool
        let page: TabPage
        /// Position in the strip when it was closed, so reopen can restore it there.
        let index: Int
    }

    init(contentRules: ContentRuleStore, sessionStore: TabSessionStore) {
        self.contentRules = contentRules
        self.sessionStore = sessionStore
        self.useVerticalTabs = BrowserPreferences.shared.useVerticalTabs
        prefsCancellable = BrowserPreferences.shared.$useVerticalTabs.sink { [weak self] value in
            guard let self, self.useVerticalTabs != value else { return }
            self.useVerticalTabs = value
        }
        rulesCancellable = contentRules.$revision.sink { [weak self] revision in
            guard revision > 0 else { return }
            self?.applyRulesToExistingWebViews()
        }
        lazyLoadCancellable = BrowserPreferences.shared.$lazyLoadBackgroundTabs
            .dropFirst()
            .sink { [weak self] _ in
                // Reevaluate live pages on the next turn. Already discarded
                // pages still restore on selection, never all at once.
                self?.scheduleUnload()
            }
        autoplayCancellable = BrowserPreferences.shared.$allowVideoAutoplay.sink { [weak self] _ in
            Task { @MainActor in
                self?.applyAutoplayPolicy()
            }
        }
        installMemoryPressureHandler()
        if !adoptPendingWindowTab() {
            if let restored = sessionStore.claimWindowSnapshot() {
                restoreSessionWindow(restored)
            } else {
                _ = newTab(privateBrowsing: false)
            }
        }
        sessionStore.register(self)
        observeSessionChanges()
    }

    deinit {
        unloadTask?.cancel()
        memoryPressureSource?.cancel()
        // A closed window drops out of the saved session on the next write.
        Task { @MainActor [sessionStore] in
            sessionStore.noteManagerClosed()
        }
    }

    func loadState(for id: UUID) -> TabLoadState? {
        loadStates[id]
    }

    var activeTab: BrowserTab? {
        tabs.first { $0.id == activeTabID }
    }

    // MARK: - Tab lifecycle

    @discardableResult
    func newTab(
        privateBrowsing: Bool = false,
        url: URL? = nil,
        focusOmnibox: Bool = true,
        showStartPage: Bool = true,
        insertionIndex: Int? = nil
    ) -> BrowserTab {
        let previouslyVisible = visibleTabIDs()
        var tab = BrowserTab(isPrivate: privateBrowsing)
        let webView = makeWebView(for: tab)
        webViews[tab.id] = webView
        if let url {
            // The connection starts here, before the tab strip animates.
            loadSubmittedPage(webView, url: url)
            tab.url = url
            tab.isLoading = true
        }
        insertTab(tab, after: nil, at: insertionIndex, select: true)

        if url == nil, showStartPage {
            loadStartPage(webView, isPrivate: privateBrowsing)
            if focusOmnibox {
                NotificationCenter.default.post(name: .blowtorchFocusLocationBar, object: self)
            }
        }
        noteVisibilityChange(from: previouslyVisible)
        return tab
    }

    /// Adds a freshly built tab to the strip and optionally selects it.
    ///
    /// Chromium opens a tab from a link directly to the right of its opener
    /// rather than at the end of the strip, so callers pass the opener id.
    /// `at` restores an explicit position (reopen closed tab). With neither, the
    /// tab is appended, which is what ⌘T and the new-tab button do.
    private func insertTab(_ tab: BrowserTab, after openerID: UUID?, at insertionIndex: Int?, select: Bool) {
        withAnimation(Self.tabStripAnimation) {
            if let insertionIndex {
                tabs.insert(tab, at: min(max(0, insertionIndex), tabs.count))
            } else if let openerID, let index = tabs.firstIndex(where: { $0.id == openerID }) {
                tabs.insert(tab, at: index + 1)
            } else {
                tabs.append(tab)
            }
            if select {
                // A new tab replaces whichever pane is focused, so it is actually visible.
                if isSplitViewEnabled {
                    if activeTabID == splitRightID {
                        splitRightID = tab.id
                    } else if splitLeftID != nil {
                        splitLeftID = tab.id
                    }
                }
                activeTabID = tab.id
            }
        }
    }

    /// Opens `url` in a new tab beside the one that requested it.
    ///
    /// Command-clicking a link passes `select: false`, so the tab loads in the
    /// background exactly like Chrome. Adding Shift makes it foreground instead.
    @discardableResult
    func openLinkInNewTab(
        url: URL,
        from opener: WKWebView?,
        select: Bool = false,
        configuration: WKWebViewConfiguration? = nil
    ) -> BrowserTab {
        let previouslyVisible = visibleTabIDs()
        let privateBrowsing = opener.flatMap { view in
            tabs.first(where: { webViews[$0.id] === view })?.isPrivate
        } ?? activeTab?.isPrivate ?? false
        var tab = BrowserTab(isPrivate: privateBrowsing)
        let webView = makeWebView(for: tab, configuration: configuration)
        webViews[tab.id] = webView
        loadSubmittedPage(webView, url: url)
        tab.url = url
        tab.isLoading = true
        let openerID = tabs.first(where: { webViews[$0.id] === opener })?.id
        insertTab(tab, after: openerID, at: nil, select: select)
        noteVisibilityChange(from: previouslyVisible)
        if !select {
            // A background tab never occupied a pane, so give it the same idle
            // policy a tab gets when it leaves the screen.
            prepareHiddenScheduling(tab.id)
        }
        return tab
    }

    /// A background tab that loaded while hidden never triggered a visibility
    /// change, so apply the normal inactive policy once its first load settles.
    func settleBackgroundTab(_ id: UUID) {
        guard !visibleTabIDs().contains(id) else { return }
        prepareHiddenScheduling(id)
    }

    func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let closing = tabs[index]
        // Remember URL so ⌘⇧T can restore — skip empty new-tab shells.
        if closing.page != .web || closing.url != nil || closing.title != "New Tab" {
            closedTabStack.append(
                ClosedTab(
                    url: closing.url,
                    title: closing.title,
                    isPrivate: closing.isPrivate,
                    page: closing.page,
                    index: index
                )
            )
            if closedTabStack.count > 25 {
                closedTabStack.removeFirst(closedTabStack.count - 25)
            }
        }

        destroyWebView(for: id)
        dropFromStrip(id)
    }

    /// Moves the tab into the next browser window without reloading the page.
    /// An empty strip gets a fresh tab so this window stays open.
    @discardableResult
    func detachForNewWindow(_ id: UUID) -> Bool {
        guard let tab = tab(for: id) else { return false }
        let webView = webViews.removeValue(forKey: id)
        if let webView {
            if let navigator = objc_getAssociatedObject(webView, &WebViewNavigator.associateKey) as? WebViewNavigator {
                navigator.tabManager = nil
            }
            webView.removeFromSuperview()
            findQueue.removeAll { $0.0 === webView }
        }
        titleObservations[id]?.invalidate()
        titleObservations.removeValue(forKey: id)
        urlObservations[id]?.invalidate()
        urlObservations.removeValue(forKey: id)
        let handoff = TabWindowHandoff(
            tab: tab,
            webView: webView,
            loadState: loadStates.removeValue(forKey: id),
            zoom: zoomFactors.removeValue(forKey: id),
            ruleRevision: appliedRuleRevision.removeValue(forKey: id),
            suspendedState: suspendedStates.removeValue(forKey: id)
        )
        suspendedOrder.removeAll { $0 == id }
        forgetPageScheduling(id)
        lastVisible.removeValue(forKey: id)
        leaveOrder.removeAll { $0 == id }
        dropFromStrip(id, focusReplacement: false)
        TabWindowQueue.enqueue(handoff)
        return true
    }

    /// Drops a tab from this strip. Caller has already released or transferred its page.
    /// `focusReplacement` is for a real close. A tab leaving for another window
    /// should not pull the keyboard back to the blank tab left behind.
    private func dropFromStrip(_ id: UUID, focusReplacement: Bool = true) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let previouslyVisible = visibleTabIDs()
        let closingLeft = splitLeftID == id
        let closingRight = splitRightID == id
        status.set("")

        withAnimation(Self.tabStripAnimation) {
            tabs.remove(at: index)

            if closingLeft || closingRight {
                let survivor = closingLeft ? splitRightID : splitLeftID
                splitLeftID = nil
                splitRightID = nil
                isSplitViewEnabled = false
                if activeTabID == id {
                    activeTabID = survivor ?? tabs[safe: index]?.id ?? tabs[safe: index - 1]?.id ?? tabs.first?.id
                }
            } else if activeTabID == id {
                // Prefer the right-hand neighbor (Chrome), then left, then first.
                activeTabID = tabs[safe: index]?.id
                    ?? tabs[safe: index - 1]?.id
                    ?? tabs.first?.id
            }
        }

        if tabs.isEmpty {
            // Closing the last tab closes its window (Chromium); the app stays
            // running, so the next window can restore a fresh strip. Moving a tab
            // out (`focusReplacement == false`) keeps this window with a blank tab.
            if focusReplacement, requestWindowClose() {
                return
            }
            newTab(focusOmnibox: focusReplacement)
        } else {
            noteVisibilityChange(from: previouslyVisible)
        }
    }

    /// Asks the hosting window to close, leaving the app running. Returns false
    /// when no window is known yet, so the caller can fall back to a fresh tab.
    private func requestWindowClose() -> Bool {
        guard let hostWindow else { return false }
        // Defer so the tab mutation finishes and SwiftUI can settle before the
        // window tears down its views.
        DispatchQueue.main.async {
            hostWindow.performClose(nil)
        }
        return true
    }

    /// Installs a tab that was moved out of another window. The page is already loaded.
    private func adoptPendingWindowTab() -> Bool {
        guard let handoff = TabWindowQueue.claim() else { return false }
        var tab = handoff.tab
        tabs = [tab]
        activeTabID = tab.id
        if let zoom = handoff.zoom {
            zoomFactors[tab.id] = zoom
        }
        guard let webView = handoff.webView else {
            if tab.page == .web {
                if let state = handoff.suspendedState {
                    suspendedStates[tab.id] = state
                    suspendedOrder = [tab.id]
                }
                _ = ensureWebView(for: tab.id)
            }
            return true
        }
        webView.isHidden = false
        webViews[tab.id] = webView
        setScheduling(.throttle, on: webView)
        loadStates[tab.id] = handoff.loadState ?? TabLoadState()
        if let revision = handoff.ruleRevision {
            appliedRuleRevision[tab.id] = revision
        }
        if let navigator = objc_getAssociatedObject(webView, &WebViewNavigator.associateKey) as? WebViewNavigator {
            navigator.tabManager = self
        }
        attachPageObservers(to: webView, tabID: tab.id)
        if tab.isSuspended {
            tab.isSuspended = false
            tabs[0] = tab
        }
        applyRules(to: webView, id: tab.id)
        return true
    }

    // MARK: - Session restore

    /// Rebuilds the strip from metadata only. No `WKWebView` is created for a
    /// background tab; the visible pane (or panes) get one because they are on
    /// screen. Any other page is created when `selectTab` asks for it.
    private func restoreSessionWindow(_ window: TabSessionWindow) {
        guard !window.tabs.isEmpty else {
            _ = newTab(privateBrowsing: false)
            return
        }
        tabs = window.tabs.map { item in
            BrowserTab(
                title: item.title,
                url: item.url,
                isPrivate: false,
                isSuspended: item.page == .web,
                page: TabPage(sessionPage: item.page)
            )
        }
        activeTabID = tabs[safe: window.activeIndex ?? 0]?.id ?? tabs.first?.id
        splitRatio = CGFloat(min(TabSessionWindow.ratioRange.upperBound, max(TabSessionWindow.ratioRange.lowerBound, window.splitRatio)))

        if window.isSplitViewEnabled,
           let left = window.splitLeftIndex, let right = window.splitRightIndex,
           tabs.indices.contains(left), tabs.indices.contains(right), left != right
        {
            splitLeftID = tabs[left].id
            splitRightID = tabs[right].id
            isSplitViewEnabled = true
        }

        if isSplitViewEnabled {
            if let left = splitLeftID, tab(for: left)?.page == .web {
                _ = ensureWebView(for: left)
            }
            if let right = splitRightID, tab(for: right)?.page == .web {
                _ = ensureWebView(for: right)
            }
        } else if let activeTabID, tab(for: activeTabID)?.page == .web {
            _ = ensureWebView(for: activeTabID)
        }
        noteVisibilityChange(from: [])
    }

    /// Snapshot for persistence. Private tabs are filtered by `TabSessionWindow`.
    func sessionWindow() -> TabSessionWindow? {
        guard !tabs.isEmpty else { return nil }
        let activeIndex = activeTabID.flatMap { id in tabs.firstIndex(where: { $0.id == id }) }
        let leftIndex = splitLeftID.flatMap { id in tabs.firstIndex(where: { $0.id == id }) }
        let rightIndex = splitRightID.flatMap { id in tabs.firstIndex(where: { $0.id == id }) }
        let inputs = tabs.map { tab in
            TabSessionTabInput(
                url: tab.url,
                title: tab.title,
                page: tab.page.sessionPage,
                isPrivate: tab.isPrivate
            )
        }
        return TabSessionWindow(
            inputs: inputs,
            activeIndex: activeIndex,
            splitLeftIndex: isSplitViewEnabled ? leftIndex : nil,
            splitRightIndex: isSplitViewEnabled ? rightIndex : nil,
            splitRatio: Double(splitRatio)
        )
    }

    /// Saves are debounced; a pending load does not rebuild the document per tick.
    private func observeSessionChanges() {
        objectWillChange
            .debounce(for: .milliseconds(700), scheduler: DispatchQueue.main)
            .sink { [sessionStore] _ in
                sessionStore.scheduleSave()
            }
            .store(in: &sessionCancellables)
    }

    func closeActiveTab() {
        guard let activeTabID else { return }
        closeTab(activeTabID)
    }

    func closeOtherTabs(keeping id: UUID) {
        let victims = tabs.map(\.id).filter { $0 != id }
        for victim in victims {
            closeTab(victim)
        }
        selectTab(id)
    }

    func closeTabsToTheRight(of id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let victims = tabs.suffix(from: index + 1).map(\.id)
        for victim in victims {
            closeTab(victim)
        }
    }

    /// Chrome-style drag reorder within the current window's strip.
    func moveTab(from sourceID: UUID, to destinationID: UUID) {
        guard sourceID != destinationID,
              let from = tabs.firstIndex(where: { $0.id == sourceID }),
              let to = tabs.firstIndex(where: { $0.id == destinationID })
        else { return }
        withAnimation(Self.tabStripAnimation) {
            let tab = tabs.remove(at: from)
            tabs.insert(tab, at: to)
        }
    }

    /// Open the history page as its own tab. One per window; a second
    /// request just selects the existing one.
    @discardableResult
    func showHistory() -> BrowserTab {
        if let existing = tabs.first(where: { $0.page == .history }) {
            if activeTabID != existing.id {
                activeWebView()?.window?.makeFirstResponder(nil)
                selectTab(existing.id)
            }
            return existing
        }

        activeWebView()?.window?.makeFirstResponder(nil)
        let previouslyVisible = visibleTabIDs()
        let tab = BrowserTab(title: "History", page: .history)
        status.set("")
        withAnimation(Self.tabStripAnimation) {
            tabs.append(tab)
            if isSplitViewEnabled {
                if activeTabID == splitRightID {
                    splitRightID = tab.id
                } else if splitLeftID != nil {
                    splitLeftID = tab.id
                }
            }
            activeTabID = tab.id
        }
        noteVisibilityChange(from: previouslyVisible)
        return tab
    }

    /// Open the downloads page as its own tab. One per window.
    @discardableResult
    func showDownloads() -> BrowserTab {
        if let existing = tabs.first(where: { $0.page == .downloads }) {
            if activeTabID != existing.id {
                activeWebView()?.window?.makeFirstResponder(nil)
                selectTab(existing.id)
            }
            return existing
        }

        activeWebView()?.window?.makeFirstResponder(nil)
        let previouslyVisible = visibleTabIDs()
        let tab = BrowserTab(title: "Downloads", page: .downloads)
        status.set("")
        withAnimation(Self.tabStripAnimation) {
            tabs.append(tab)
            if isSplitViewEnabled {
                if activeTabID == splitRightID {
                    splitRightID = tab.id
                } else if splitLeftID != nil {
                    splitLeftID = tab.id
                }
            }
            activeTabID = tab.id
        }
        noteVisibilityChange(from: previouslyVisible)
        return tab
    }

    /// Open the bookmarks page as its own tab. One per window.
    @discardableResult
    func showBookmarks() -> BrowserTab {
        if let existing = tabs.first(where: { $0.page == .bookmarks }) {
            if activeTabID != existing.id {
                activeWebView()?.window?.makeFirstResponder(nil)
                selectTab(existing.id)
            }
            return existing
        }

        activeWebView()?.window?.makeFirstResponder(nil)
        let previouslyVisible = visibleTabIDs()
        let tab = BrowserTab(title: "Bookmarks", page: .bookmarks)
        status.set("")
        withAnimation(Self.tabStripAnimation) {
            tabs.append(tab)
            if isSplitViewEnabled {
                if activeTabID == splitRightID {
                    splitRightID = tab.id
                } else if splitLeftID != nil {
                    splitLeftID = tab.id
                }
            }
            activeTabID = tab.id
        }
        noteVisibilityChange(from: previouslyVisible)
        return tab
    }

    func toggleActiveBookmark() {
        guard let tab = activeTab,
              tab.page == .web,
              let url = tab.url
        else { return }
        let title = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
        BookmarkManager.shared.toggle(url: url, title: title)
    }

    /// Navigate the active tab to the configured start page (Chrome Home).
    func goHome() {
        if activeTab?.page != .web {
            newTab()
            return
        }
        guard let webView = activeWebView() else { return }
        loadStartPage(webView, isPrivate: activeTab?.isPrivate ?? false, replace: true)
        if var tab = activeTab {
            tab.url = nil
            tab.title = "New Tab"
            tab.canGoBack = webView.canGoBack
            tab.canGoForward = webView.canGoForward
            updateTab(tab)
        }
        NotificationCenter.default.post(name: .blowtorchFocusLocationBar, object: self)
    }

    @discardableResult
    func reopenClosedTab() -> BrowserTab? {
        guard let closed = closedTabStack.popLast() else { return nil }
        if closed.page == .history {
            return showHistory()
        }
        if closed.page == .downloads {
            return showDownloads()
        }
        if closed.page == .bookmarks {
            return showBookmarks()
        }
        return newTab(privateBrowsing: closed.isPrivate, url: closed.url, focusOmnibox: false, insertionIndex: closed.index)
    }

    func copyActiveURL() {
        guard let url = activeTab?.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    func adjustZoom(_ delta: CGFloat) {
        guard let id = activeTabID, let webView = activeWebView() else { return }
        let current = zoomFactors[id] ?? webView.pageZoom
        let next = ((min(3.0, max(0.5, current + delta)) * 10).rounded()) / 10
        guard abs(next - current) > 0.001 else { return }
        webView.pageZoom = next
        if abs(next - 1) < 0.01 {
            zoomFactors[id] = nil
        } else {
            zoomFactors[id] = next
        }
    }

    func resetZoom() {
        guard let id = activeTabID else { return }
        activeWebView()?.pageZoom = 1
        zoomFactors[id] = nil
    }

    func findInActiveTab(_ query: String, backwards: Bool, completion: @escaping (Bool) -> Void) {
        guard let webView = activeWebView() else {
            completion(false)
            return
        }
        findQueue.append((webView, query, backwards, completion))
        pumpFindQueue()
    }

    /// Drop the yellow find overlay. An empty `find` is a no-op on this WebKit,
    /// so search for a private-use token that will not occur in a page.
    func clearFindHighlight() {
        clearFindHighlight(in: activeWebView())
    }

    func clearFindHighlight(in webView: WKWebView?) {
        guard let webView else { return }
        findQueue.append((webView, Self.findClearQuery, false, { _ in }))
        pumpFindQueue()
    }

    private func pumpFindQueue() {
        guard !findInFlight, !findQueue.isEmpty else { return }
        let (webView, query, backwards, completion) = findQueue.removeFirst()
        findInFlight = true
        let config = WKFindConfiguration()
        config.backwards = backwards
        config.wraps = true
        config.caseSensitive = false
        webView.find(query, configuration: config) { [weak self] result in
            DispatchQueue.main.async {
                completion(result.matchFound)
                self?.findInFlight = false
                self?.pumpFindQueue()
            }
        }
    }

    func selectTab(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        let previouslyVisible = visibleTabIDs()
        if isSplitViewEnabled, id != splitLeftID, id != splitRightID {
            // Show the chosen tab in the focused pane. The other pane stays put.
            if activeTabID == splitRightID {
                splitRightID = id
            } else {
                splitLeftID = id
            }
        }
        if activeTabID != id {
            status.set("")
            activeTabID = id
        }
        if tab(for: id)?.page == .web {
            _ = ensureWebView(for: id)
        }
        if isSplitViewEnabled {
            if let splitLeftID, tab(for: splitLeftID)?.page == .web {
                _ = ensureWebView(for: splitLeftID)
            }
            if let splitRightID, tab(for: splitRightID)?.page == .web {
                _ = ensureWebView(for: splitRightID)
            }
        }
        noteVisibilityChange(from: previouslyVisible)
    }

    /// Click inside a pane. Focus follows the pointer; the pages do not trade places.
    func focusPane(_ id: UUID) {
        guard isSplitViewEnabled, id == splitLeftID || id == splitRightID, activeTabID != id else { return }
        status.set("")
        activeTabID = id
    }

    /// Chrome: ⌘1…⌘8 select tab by 1-based index; ⌘9 jumps to last.
    func selectTab(atOneBasedIndex index: Int) {
        guard !tabs.isEmpty else { return }
        if index >= 9 {
            if let last = tabs.last?.id { selectTab(last) }
            return
        }
        let i = index - 1
        guard tabs.indices.contains(i) else { return }
        selectTab(tabs[i].id)
    }

    func selectNextTab() {
        guard let activeTabID,
              let index = tabs.firstIndex(where: { $0.id == activeTabID }),
              !tabs.isEmpty
        else { return }
        selectTab(tabs[(index + 1) % tabs.count].id)
    }

    func selectPreviousTab() {
        guard let activeTabID,
              let index = tabs.firstIndex(where: { $0.id == activeTabID }),
              !tabs.isEmpty
        else { return }
        selectTab(tabs[(index - 1 + tabs.count) % tabs.count].id)
    }

    func webView(for id: UUID) -> WKWebView? {
        ensureWebView(for: id)
    }

    func activeWebView() -> WKWebView? {
        guard let activeTabID, activeTab?.page == .web else { return nil }
        return ensureWebView(for: activeTabID)
    }

    // MARK: - Navigation

    func navigateActive(to raw: String) {
        // Internal pages stay put. An address typed there opens in a new tab.
        if activeTab?.page != .web {
            switch LocationResolver.resolve(raw) {
            case .startPage:
                newTab()
            case .url(let destination):
                newTab(url: destination, focusOmnibox: false)
            }
            return
        }
        guard let webView = activeWebView() else { return }
        navigate(webView, tabID: activeTabID, to: raw)
    }

    func navigate(_ webView: WKWebView, tabID: UUID?, to raw: String) {
        switch LocationResolver.resolve(raw) {
        case .startPage:
            loadStartPage(webView, isPrivate: tab(for: tabID)?.isPrivate ?? false)
            if var tab = tab(for: tabID) {
                tab.url = nil
                tab.title = "New Tab"
                updateTab(tab)
            }
        case .url(let destination):
            loadSubmittedPage(webView, url: destination)
            if var tab = tab(for: tabID) {
                tab.url = destination
                tab.isLoading = true
                updateTab(tab)
            }
        }
    }

    /// Target for `window.open` / `target=_blank`.
    ///
    /// WebKit loads `navigationAction.request` into the returned view, including
    /// POST bodies. Loading here as well would navigate twice and drop that body.
    /// The configuration WebKit passes keeps the opener's process pool so
    /// `window.opener` still resolves.
    func openSpawnedTab(
        configuration: WKWebViewConfiguration,
        requestURL: URL?,
        from opener: WKWebView
    ) -> WKWebView {
        let previouslyVisible = visibleTabIDs()
        let openerID = tabs.first(where: { webViews[$0.id] === opener })?.id
        let privateBrowsing = openerID.flatMap { id in tabs.first(where: { $0.id == id })?.isPrivate } ?? false
        var tab = BrowserTab(isPrivate: privateBrowsing)
        if let requestURL,
           let scheme = requestURL.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            tab.url = requestURL
        }
        let webView = makeWebView(for: tab, configuration: configuration)
        webViews[tab.id] = webView
        // A popup opened beside its opener, matching Chromium's new-tab placement.
        insertTab(tab, after: openerID, at: nil, select: true)
        noteVisibilityChange(from: previouslyVisible)
        return webView
    }

    func goBack() { activeWebView()?.goBack() }
    func goForward() { activeWebView()?.goForward() }
    func reload() {
        guard let webView = activeWebView() else { return }
        if isCommittedStartPage(webView) {
            loadStartPage(webView, isPrivate: activeTab?.isPrivate ?? false, replace: true)
            return
        }
        // The error document is an about: page, but the failed URL is still on the tab.
        if webView.url?.scheme?.lowercased() == "about", let failed = activeTab?.url {
            loadSubmittedPage(webView, url: failed)
            return
        }
        webView.reload()
    }

    /// Chrome's ⌘⇧R: reload while bypassing the cache.
    func hardReload() {
        guard let webView = activeWebView() else { return }
        if isCommittedStartPage(webView) {
            loadStartPage(webView, isPrivate: activeTab?.isPrivate ?? false, replace: true)
            return
        }
        if webView.url?.scheme?.lowercased() == "about", let failed = activeTab?.url {
            loadSubmittedPage(webView, url: failed)
            return
        }
        webView.reloadFromOrigin()
    }

    /// Chrome's ⌘P: print the current page.
    func printActivePage() {
        guard let webView = activeWebView(), let window = webView.window else { return }
        let operation = webView.printOperation(with: NSPrintInfo.shared)
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }
    func stopLoading() {
        activeWebView()?.stopLoading()
        if let activeTabID {
            loadStates[activeTabID]?.apply(progress: 0, isLoading: false)
        }
        if var tab = activeTab {
            tab.isLoading = false
            updateTab(tab)
        }
    }

    func setLoad(progress: Double? = nil, isLoading: Bool? = nil, for id: UUID) {
        loadStates[id]?.apply(progress: progress, isLoading: isLoading)
    }

    // MARK: - Split view

    func toggleSplitView() {
        let previouslyVisible = visibleTabIDs()
        if isSplitViewEnabled {
            isSplitViewEnabled = false
            splitLeftID = nil
            splitRightID = nil
            noteVisibilityChange(from: previouslyVisible)
            return
        }
        guard let active = activeTabID else { return }
        let other: UUID
        if let existing = nextTabID(after: active) {
            other = existing
        } else {
            let created = newTab(privateBrowsing: activeTab?.isPrivate ?? false, focusOmnibox: false)
            other = created.id
            activeTabID = active
        }
        guard other != active else { return }
        splitLeftID = active
        splitRightID = other
        isSplitViewEnabled = true
        if tab(for: active)?.page == .web {
            _ = ensureWebView(for: active)
        }
        if tab(for: other)?.page == .web {
            _ = ensureWebView(for: other)
        }
        noteVisibilityChange(from: previouslyVisible)
    }

    private func nextTabID(after id: UUID) -> UUID? {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else {
            return tabs.first(where: { $0.id != id })?.id
        }
        if let right = tabs[safe: index + 1]?.id { return right }
        return tabs.first(where: { $0.id != id })?.id
    }

    // MARK: - WebView factory

    private func applyRulesToExistingWebViews() {
        for (id, webView) in webViews {
            applyRules(to: webView, id: id)
        }
    }

    /// Content rules compile after the first tab exists. Install once per revision
    /// so a launch doesn't pay WebKit's rule compile on every new tab.
    private func applyRules(to webView: WKWebView, id: UUID) {
        let revision = contentRules.revision
        guard revision > 0 else { return }
        if appliedRuleRevision[id] == revision { return }
        let controller = webView.configuration.userContentController
        if appliedRuleRevision[id] != nil {
            controller.removeAllContentRuleLists()
        }
        contentRules.apply(to: controller)
        appliedRuleRevision[id] = revision
    }

    /// The configuration flag is read when a page starts. Push it onto views
    /// that already exist so the setting applies without recreating them.
    private func applyAutoplayPolicy() {
        let types = PageConfiguration.mediaTypesRequiringUserAction
        for webView in webViews.values {
            guard webView.configuration.mediaTypesRequiringUserActionForPlayback != types else { continue }
            webView.configuration.mediaTypesRequiringUserActionForPlayback = types
        }
    }

    private func makeWebView(for tab: BrowserTab, configuration: WKWebViewConfiguration? = nil) -> WKWebView {
        let config: WKWebViewConfiguration
        if let configuration {
            // Keep the process pool and data store. Drop the opener's content
            // controller so its handlers and page scripts are not reused.
            configuration.userContentController = WKUserContentController()
            config = configuration
        } else {
            config = PageConfiguration.makeConfiguration(privateBrowsing: tab.isPrivate)
        }
        PageConfiguration.applyScheduling(config)
        // Popup configurations are WebKit's, so they do not pass through makeConfiguration.
        PageConfiguration.applyBrowserIdentity(config)
        loadStates[tab.id] = TabLoadState()
        let coordinator = WebViewNavigator(tabID: tab.id, tabManager: self)
        config.userContentController.addUserScript(PageBridge.statusScript)
        config.userContentController.addUserScript(PageBridge.linkScript)
        config.userContentController.add(coordinator, name: "blowtorch")
        config.userContentController.add(coordinator, name: PageBridge.statusHandler)
        config.userContentController.add(coordinator, name: PageBridge.linkHandler)

        let webView = WKWebView(frame: .zero, configuration: config)
        PageConfiguration.tune(webView)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        coordinator.attachProgressObserver(to: webView)
        attachPageObservers(to: webView, tabID: tab.id)
        // Retain coordinator via associated object on the web view.
        objc_setAssociatedObject(
            webView,
            &WebViewNavigator.associateKey,
            coordinator,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
        applyRules(to: webView, id: tab.id)
        return webView
    }

    private func attachPageObservers(to webView: WKWebView, tabID: UUID) {
        titleObservations[tabID]?.invalidate()
        urlObservations[tabID]?.invalidate()

        titleObservations[tabID] = webView.observe(\.title, options: [.new]) { [weak self] webView, _ in
            let title = webView.title
            runOnMainActor {
                self?.publishTitle(title, for: tabID)
            }
        }
        urlObservations[tabID] = webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
            let url = webView.url
            let canBack = webView.canGoBack
            let canForward = webView.canGoForward
            runOnMainActor {
                self?.publishURL(url, canGoBack: canBack, canGoForward: canForward, for: tabID)
            }
        }
    }

    private func publishTitle(_ title: String?, for id: UUID) {
        guard var tab = tab(for: id) else { return }
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty, trimmed != tab.title else { return }
        tab.title = trimmed
        updateTab(tab)
    }

    private func publishURL(_ url: URL?, canGoBack: Bool, canGoForward: Bool, for id: UUID) {
        guard var tab = tab(for: id) else { return }
        let publicURL = WebViewNavigator.publicURL(from: url)
        var changed = false
        if tab.url != publicURL {
            // Don't clobber a pending omnibox URL with the previous committed page.
            // Also keep the failed URL while the about: error page is showing.
            let keepFailedURL = publicURL == nil && tab.title == "Page unavailable" && tab.url != nil
            if keepFailedURL {
                // no-op
            } else if publicURL != nil || !tab.isLoading {
                tab.url = publicURL
                changed = true
            }
        }
        if tab.canGoBack != canGoBack {
            tab.canGoBack = canGoBack
            changed = true
        }
        if tab.canGoForward != canGoForward {
            tab.canGoForward = canGoForward
            changed = true
        }
        if changed { updateTab(tab) }
    }

    private func isCommittedStartPage(_ webView: WKWebView) -> Bool {
        // Only the start-page file. The error document is also an about: URL, and
        // treating every about: page as the new tab makes ⌘R abandon the failed URL.
        guard let url = webView.url else { return false }
        return StartPage.isResourceURL(url)
    }

    private func loadStartPage(_ webView: WKWebView, isPrivate: Bool, replace: Bool = false) {
        let engine = BrowserPreferences.shared.searchEngine.title
        // `loadFileURL` pushes a back-forward entry. Reloading the page that is
        // already showing does not, and still picks up a start page rewritten
        // since the last load.
        if replace, let url = webView.url, StartPage.isResourceURL(url) {
            let file = StartPage.prepare(searchEngineName: engine, isPrivate: isPrivate)
            if url.lastPathComponent == file.lastPathComponent {
                webView.reloadFromOrigin()
                return
            }
            webView.loadFileURL(file, allowingReadAccessTo: StartPage.directory)
            return
        }
        StartPage.load(into: webView, searchEngineName: engine, isPrivate: isPrivate)
    }

    private func visibleTabIDs() -> Set<UUID> {
        if isSplitViewEnabled {
            return Set([splitLeftID, splitRightID, activeTabID].compactMap { $0 })
        }
        return Set([activeTabID].compactMap { $0 })
    }

    /// Record tabs that just left the screen. The page stays loaded. An idle one
    /// is suspended; playback, a load, and capture keep running.
    private func noteVisibilityChange(from previous: Set<UUID>) {
        let visible = visibleTabIDs()
        let now = Date()
        for id in visible {
            processSuspended.remove(id)
            playbackActive.remove(id)
            releaseIfQuiet.remove(id)
            if let webView = webViews[id] {
                setScheduling(.throttle, on: webView)
            }
        }
        for id in previous where !visible.contains(id) && webViews[id] != nil {
            lastVisible[id] = now
            leaveOrder.removeAll { $0 == id }
            leaveOrder.append(id)
            processSuspended.remove(id)
            prepareHiddenScheduling(id)
        }
        scheduleUnload()
        schedulePark()
    }

    /// Decide the inactive policy before the view leaves the window.
    /// A start page suspends immediately. A load or a capture stays unsuspended.
    /// Anything else stays in the window, unsuspended, until a playback check
    /// says it is quiet. SwiftUI removes the tab's host on the next turn, so
    /// the web view is reparented first.
    private func prepareHiddenScheduling(_ id: UUID) {
        playbackActive.remove(id)
        guard let tab = tab(for: id), let webView = webViews[id] else { return }
        if keepsPageAlive(webView) || tab.isLoading {
            setScheduling(.none, on: webView)
            return
        }
        if isAbandonedStartPage(tab) {
            setScheduling(.suspend, on: webView)
            processSuspended.insert(id)
            webView.removeFromSuperview()
            return
        }
        // Ask while the page is still on screen, then park it offscreen so
        // SwiftUI can drop the old host without detaching the web view first.
        setScheduling(.none, on: webView)
        requestHiddenResolution(id, releaseIfQuiet: false)
        holdInWindow(webView)
    }

    /// Park a hidden page inside its window until the playback check finishes.
    /// The host sits offscreen so it cannot cover the tab that just became visible.
    private func holdInWindow(_ webView: WKWebView) {
        guard let window = webView.window ?? NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }),
              let content = window.contentView
        else { return }
        let host = holdingHost(for: window, content: content)
        if webView.superview !== host {
            host.addSubview(webView)
        }
        // Keep the page at its last size. Resizing it to the parking host would
        // force a fresh full-size compositor surface and a relayout for a page
        // that is on its way to idle; a smaller pane keeps a smaller surface.
        if webView.frame.isEmpty {
            webView.frame = host.bounds
        }
    }

    private func holdingHost(for window: NSWindow, content: NSView) -> NSView {
        let key = ObjectIdentifier(window)
        if let host = holdingHosts[key]?.view { return host }
        // A window that closed may leave a stale entry behind. ObjectIdentifiers
        // are reused, so drop the dead one before creating a new host.
        holdingHosts = holdingHosts.filter { $0.value.view != nil }
        let host = NSView(frame: NSRect(x: -8_000, y: -8_000, width: 1_200, height: 800))
        host.translatesAutoresizingMaskIntoConstraints = true
        host.autoresizingMask = []
        content.addSubview(host)
        holdingHosts[key] = HeldView(view: host)
        return host
    }

    private final class HeldView {
        weak var view: NSView?
        init(view: NSView) { self.view = view }
    }

    /// After SwiftUI embeds the tab that just became visible, detach the rest.
    /// A second pass catches a host that put a background page back in the window.
    private func schedulePark() {
        guard !parkScheduled else { return }
        parkScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.parkBackgroundWebViews()
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.parkScheduled = false
                        self.parkBackgroundWebViews()
                    }
                }
            }
        }
    }

    /// Leave background pages out of every window. Fullscreen, camera, and
    /// microphone own the view, so those stay where WebKit put them.
    /// A page waiting on a playback check, and a page that is playing, stays
    /// in the window until the check says it is quiet.
    private func parkBackgroundWebViews() {
        let visible = visibleTabIDs()
        for (id, webView) in webViews where !visible.contains(id) {
            if suspendChecks.contains(id) || playbackActive.contains(id) { continue }
            detachBackgroundWebView(webView)
        }
        pruneHoldingHosts()
    }

    private func detachBackgroundWebView(_ webView: WKWebView) {
        if webView.fullscreenState != .notInFullscreen { return }
        if webView.cameraCaptureState == .active || webView.microphoneCaptureState == .active { return }
        // Detach so an idle page can be suspended. The page stays loaded.
        guard webView.superview != nil else { return }
        webView.removeFromSuperview()
    }

    /// Drop an offscreen parking host once it holds no page. Leaving empty hosts
    /// in the window keeps a view around for every tab that ever went idle.
    private func pruneHoldingHosts() {
        for (key, held) in holdingHosts {
            guard let host = held.view else {
                holdingHosts.removeValue(forKey: key)
                continue
            }
            guard host.subviews.isEmpty else { continue }
            host.removeFromSuperview()
            holdingHosts.removeValue(forKey: key)
        }
    }

    private func installMemoryPressureHandler() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            let event = source.data
            Task { @MainActor in
                self?.handleMemoryPressure(event)
            }
        }
        source.activate()
        memoryPressureSource = source
    }

    /// Warning shrinks the resident budget and drops reusable caches. Critical
    /// also releases the oldest idle pages and their interaction snapshots.
    /// Pressure ending restores the normal budget; pages already released still
    /// restore on selection, so nothing is recreated eagerly.
    private func handleMemoryPressure(_ event: DispatchSource.MemoryPressureEvent) {
        if event.contains(.normal) {
            guard backgroundBudgetOverride != nil || criticalUnloadPending else { return }
            backgroundBudgetOverride = nil
            scheduleUnload()
            return
        }
        // A cache purged here costs nothing on screen and will refill on demand.
        FaviconStore.shared.purgeHostCache()
        NavigationPreheat.shared.reset()
        backgroundBudgetOverride = Self.pressuredResidentBackgroundPages
        if event.contains(.critical) {
            criticalUnloadPending = true
            // Trade restorable back-forward lists for the memory their snapshots hold.
            dropOldSuspendedStates(keeping: 1)
        }
        scheduleUnload()
    }

    /// Release interaction snapshots beyond `keep`, oldest first. A dropped
    /// snapshot means that tab reloads without its history when restored.
    private func dropOldSuspendedStates(keeping keep: Int) {
        while suspendedOrder.count > keep {
            let dropped = suspendedOrder.removeFirst()
            suspendedStates.removeValue(forKey: dropped)
            guard var tab = tab(for: dropped), tab.isSuspended else { continue }
            guard tab.canGoBack || tab.canGoForward else { continue }
            tab.canGoBack = false
            tab.canGoForward = false
            updateTab(tab)
        }
    }

    private func scheduleUnload() {
        unloadPending = true
        guard unloadTask == nil else { return }
        unloadGeneration += 1
        let generation = unloadGeneration
        unloadTask = Task { @MainActor [weak self] in
            await Task.yield()
            var running = true
            while running, !Task.isCancelled {
                // Ask, then sleep without holding the manager. A closed window
                // can release its pages during the wait.
                switch self?.nextUnloadStep() {
                case .stop, nil:
                    running = false
                case .again:
                    break
                case .wait:
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
            guard let self, self.unloadGeneration == generation else { return }
            self.unloadTask = nil
            if self.unloadPending, !Task.isCancelled {
                self.scheduleUnload()
            }
        }
    }

    private enum UnloadStep {
        case stop
        case again
        case wait
    }

    /// One pass over hidden pages. Returns whether the loop should stop, repeat
    /// now, or wait for a warm new tab / a playing page.
    private func nextUnloadStep() -> UnloadStep {
        let critical = criticalUnloadPending
        criticalUnloadPending = false
        unloadPending = false
        let stillWaiting = refreshHiddenPages(allowCriticalUnload: critical)
        if unloadPending { return .again }
        return stillWaiting ? .wait : .stop
    }

    /// The most recently hidden real page, while it is still inside the warm window.
    private func warmHiddenID(now: Date, visible: Set<UUID>) -> UUID? {
        for id in leaveOrder.reversed() {
            guard !visible.contains(id), webViews[id] != nil, tab(for: id)?.url != nil else { continue }
            let age = now.timeIntervalSince(lastVisible[id] ?? .distantPast)
            if age < Self.warmBackgroundInterval {
                return id
            }
            return nil
        }
        return nil
    }

    /// Start page with nothing to restore. Home-from-a-real-page keeps Back, so
    /// that web view stays alive.
    private func isAbandonedStartPage(_ tab: BrowserTab) -> Bool {
        tab.page == .web
            && tab.url == nil
            && !tab.isLoading
            && !tab.canGoBack
            && !tab.canGoForward
    }

    /// Hidden pages that exceed the resident budget, oldest first. Only quiet,
    /// visited pages are candidates; the tab just left, pages that are loading,
    /// playing, or capturing a device are never evicted here. The unload toggle
    /// and a critical memory event already release everything they can, so the
    /// budget only matters while pages are otherwise kept resident.
    private func overBudgetHiddenIDs(visible: Set<UUID>, warmID: UUID?) -> Set<UUID> {
        // Pressure lowers the budget so an idle session sheds content processes
        // early. The unload toggle already releases everything it can.
        let budget = backgroundBudgetOverride ?? Self.maxResidentBackgroundPages
        guard webViews.count > budget,
              !BrowserPreferences.shared.lazyLoadBackgroundTabs else { return [] }
        let candidates: [(id: UUID, shown: Date)] = tabs.compactMap { tab in
            let id = tab.id
            guard !visible.contains(id), id != warmID, tab.page == .web, tab.url != nil else { return nil }
            guard let webView = webViews[id], !keepsPageAlive(webView), !tab.isLoading else { return nil }
            guard !playbackActive.contains(id) else { return nil }
            return (id, lastVisible[id] ?? .distantPast)
        }
        let overflow = candidates.count - budget
        guard overflow > 0 else { return [] }
        return Set(candidates.sorted { $0.shown < $1.shown }.prefix(overflow).map { $0.id })
    }

    /// Suspend quiet hidden processes. Release an abandoned new tab after the
    /// warm window. The unload toggle, and a critical memory event, release
    /// idle visited pages too. Returns whether a later pass might decide more.
    @discardableResult
    private func refreshHiddenPages(allowCriticalUnload: Bool) -> Bool {
        let now = Date()
        let visible = visibleTabIDs()
        let unloadEnabled = BrowserPreferences.shared.lazyLoadBackgroundTabs
        let warmID = warmHiddenID(now: now, visible: visible)
        // Bound how many hidden pages stay resident. Unloading-off keeps pages
        // live for an instant switch, but a big idle session must not hold a
        // content process for every tab. Pages past the budget are released
        // with a snapshot, exactly like the unload toggle does.
        let overBudget = overBudgetHiddenIDs(visible: visible, warmID: warmID)
        var stillWaiting = false

        for id in visible {
            processSuspended.remove(id)
            playbackActive.remove(id)
            releaseIfQuiet.remove(id)
            if let webView = webViews[id] {
                setScheduling(.throttle, on: webView)
            }
        }

        for tab in tabs {
            let id = tab.id
            guard !visible.contains(id), tab.page == .web, let webView = webViews[id] else { continue }

            if keepsPageAlive(webView) {
                processSuspended.remove(id)
                setScheduling(.none, on: webView)
                stillWaiting = true
                continue
            }

            if unloadEnabled, id == warmID {
                processSuspended.remove(id)
                setScheduling(tab.isLoading ? .none : .throttle, on: webView)
                detachBackgroundWebView(webView)
                stillWaiting = true
                continue
            }

            // The unload toggle drops a background load and a blank tab immediately.
            if unloadEnabled, tab.url == nil || tab.isLoading {
                suspendWebView(for: id, keepState: false)
                continue
            }

            if tab.isLoading {
                processSuspended.remove(id)
                setScheduling(.none, on: webView)
                detachBackgroundWebView(webView)
                stillWaiting = true
                continue
            }

            if playbackActive.contains(id), !allowCriticalUnload {
                processSuspended.remove(id)
                setScheduling(.throttle, on: webView)
                continue
            }
            playbackActive.remove(id)

            let blank = isAbandonedStartPage(tab)
            let age = now.timeIntervalSince(lastVisible[id] ?? .distantPast)
            if blank, age < Self.warmBackgroundInterval {
                stillWaiting = true
            }
            let releaseVisited = allowCriticalUnload && id != warmID && tab.url != nil
            let releaseBlank = blank && age >= Self.warmBackgroundInterval
            let wantsRelease = (unloadEnabled && id != warmID) || releaseBlank || releaseVisited || overBudget.contains(id)

            if wantsRelease, processSuspended.contains(id) {
                let keepState = tab.url != nil
                suspendWebView(for: id, keepState: keepState)
                continue
            }
            if wantsRelease, blank, !unloadEnabled {
                suspendWebView(for: id, keepState: false)
                continue
            }
            if !wantsRelease, processSuspended.contains(id) {
                setScheduling(.suspend, on: webView)
                detachBackgroundWebView(webView)
                continue
            }

            stillWaiting = true
            requestHiddenResolution(id, releaseIfQuiet: wantsRelease)
        }
        pruneHoldingHosts()
        return stillWaiting
    }

    /// A load on a hidden page runs. Showing the page resumes a suspended process.
    func noteNavigationBegan(_ id: UUID) {
        processSuspended.remove(id)
        playbackActive.remove(id)
        releaseIfQuiet.remove(id)
        // Drop a playback check that started before this load. Its late answer
        // must not suspend a page that is fetching.
        suspendChecks.remove(id)
        guard let webView = webViews[id] else { return }
        if visibleTabIDs().contains(id) {
            setScheduling(.throttle, on: webView)
        } else {
            setScheduling(.none, on: webView)
        }
    }

    func noteNavigationFinished(_ id: UUID) {
        guard webViews[id] != nil, !visibleTabIDs().contains(id) else { return }
        scheduleUnload()
    }

    private func setScheduling(_ policy: WKPreferences.InactiveSchedulingPolicy, on webView: WKWebView) {
        let preferences = webView.configuration.preferences
        guard preferences.inactiveSchedulingPolicy != policy else { return }
        preferences.inactiveSchedulingPolicy = policy
    }

    private func forgetPageScheduling(_ id: UUID) {
        processSuspended.remove(id)
        playbackActive.remove(id)
        releaseIfQuiet.remove(id)
        suspendChecks.remove(id)
    }

    /// Camera, microphone, and fullscreen own the page. Playback state is asked
    /// separately so a quiet page is not pinned by a script that never returns.
    private func keepsPageAlive(_ webView: WKWebView?) -> Bool {
        guard let webView else { return false }
        if webView.fullscreenState != .notInFullscreen { return true }
        return webView.cameraCaptureState == .active || webView.microphoneCaptureState == .active
    }

    private func requestHiddenResolution(_ id: UUID, releaseIfQuiet wantsRelease: Bool) {
        guard let webView = webViews[id] else { return }
        if wantsRelease {
            releaseIfQuiet.insert(id)
        } else {
            releaseIfQuiet.remove(id)
        }
        guard !suspendChecks.contains(id) else { return }
        suspendChecks.insert(id)
        webView.requestMediaPlaybackState { [weak self] state in
            let playing = state == .playing
            Task { @MainActor in
                self?.finishHiddenResolution(id, playing: playing)
            }
        }
        // A page that never answers must not keep its process running.
        // A later answer that says it is playing still wins, so a slow
        // callback can undo this.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            self?.finishHiddenResolution(id, playing: false)
        }
    }

    /// Sets the scheduling policy before detaching, so the inactive transition
    /// observes it. A playing page stays throttled. WebKit does not treat a
    /// playing page as idle, so detaching it leaves the audio running.
    private func finishHiddenResolution(_ id: UUID, playing: Bool) {
        // Playing wins even when the timeout already took the check.
        guard playing || suspendChecks.remove(id) != nil else { return }
        if playing { suspendChecks.remove(id) }
        let wantsRelease = releaseIfQuiet.contains(id)
        releaseIfQuiet.remove(id)
        guard let webView = webViews[id] else { return }
        guard !visibleTabIDs().contains(id) else {
            playbackActive.remove(id)
            processSuspended.remove(id)
            setScheduling(.throttle, on: webView)
            return
        }
        if playing || keepsPageAlive(webView) {
            processSuspended.remove(id)
            lastVisible[id] = Date()
            let staysActive = keepsPageAlive(webView)
            setScheduling(staysActive ? .none : .throttle, on: webView)
            if staysActive {
                playbackActive.remove(id)
            } else {
                playbackActive.insert(id)
            }
            // Leave the window only after the policy is set, while media is
            // still playing, so the inactive transition keeps that playback.
            detachBackgroundWebView(webView)
            return
        }
        playbackActive.remove(id)
        // Read the snapshot while the process is still running. A later
        // critical unload can find interactionState nil once the process
        // is suspended, and this copy is what restore uses.
        if let state = webView.interactionState {
            rememberSuspendedState(state, id: id)
        }
        if tab(for: id)?.isLoading == true {
            processSuspended.remove(id)
            setScheduling(.none, on: webView)
            detachBackgroundWebView(webView)
            return
        }
        // The unload toggle keeps the page just left running for the warm window.
        if BrowserPreferences.shared.lazyLoadBackgroundTabs,
           warmHiddenID(now: Date(), visible: visibleTabIDs()) == id {
            processSuspended.remove(id)
            setScheduling(.throttle, on: webView)
            detachBackgroundWebView(webView)
            return
        }
        if wantsRelease {
            let keepState = tab(for: id)?.url != nil && tab(for: id)?.isLoading != true
            suspendWebView(for: id, keepState: keepState)
            return
        }
        setScheduling(.suspend, on: webView)
        processSuspended.insert(id)
        detachBackgroundWebView(webView)
    }

    private func suspendWebView(for id: UUID, keepState: Bool) {
        forgetPageScheduling(id)
        if let webView = webViews[id] {
            let zoom = webView.pageZoom
            let stored: CGFloat? = abs(zoom - 1) < 0.001 ? nil : zoom
            if zoomFactors[id] != stored {
                zoomFactors[id] = stored
            }
        }
        if keepState, let webView = webViews[id], let state = webView.interactionState {
            rememberSuspendedState(state, id: id)
        } else if keepState, suspendedStates[id] != nil {
            // The process was already suspended, so the live snapshot may be
            // nil. Keep the one taken when the page went idle.
        } else {
            suspendedStates.removeValue(forKey: id)
            suspendedOrder.removeAll { $0 == id }
        }
        let kept = suspendedStates[id] != nil
        releaseWebView(id, discardChromeCache: false)
        guard var tab = tab(for: id) else { return }
        var changed = false
        if !tab.isSuspended {
            tab.isSuspended = true
            changed = true
        }
        if tab.isLoading {
            tab.isLoading = false
            changed = true
        }
        if !kept && (tab.canGoBack || tab.canGoForward) {
            tab.canGoBack = false
            tab.canGoForward = false
            changed = true
        }
        if changed { updateTab(tab) }
    }

    private func rememberSuspendedState(_ state: Any, id: UUID) {
        suspendedStates[id] = state
        suspendedOrder.removeAll { $0 == id }
        suspendedOrder.append(id)
        while suspendedOrder.count > Self.suspendedStateCap {
            let dropped = suspendedOrder.removeFirst()
            guard dropped != id else { continue }
            suspendedStates.removeValue(forKey: dropped)
            guard var tab = tab(for: dropped), tab.isSuspended else { continue }
            guard tab.canGoBack || tab.canGoForward else { continue }
            tab.canGoBack = false
            tab.canGoForward = false
            updateTab(tab)
        }
    }

    @discardableResult
    private func ensureWebView(for id: UUID) -> WKWebView? {
        if let existing = webViews[id] {
            if visibleTabIDs().contains(id) {
                processSuspended.remove(id)
                releaseIfQuiet.remove(id)
                setScheduling(.throttle, on: existing)
            }
            return existing
        }
        guard var tab = tab(for: id), tab.page == .web else { return nil }
        let webView = makeWebView(for: tab)
        webViews[id] = webView
        let showsNow = visibleTabIDs().contains(id)
        if !showsNow {
            // A restored page may load before the maintenance pass sees it.
            setScheduling(.none, on: webView)
        }
        if tab.url == nil {
            suspendedStates.removeValue(forKey: id)
            suspendedOrder.removeAll { $0 == id }
            loadStartPage(webView, isPrivate: tab.isPrivate)
        } else if let state = suspendedStates.removeValue(forKey: id) {
            suspendedOrder.removeAll { $0 == id }
            webView.interactionState = state
        } else if let url = tab.url {
            loadSubmittedPage(webView, url: url)
        }
        if showsNow {
            setScheduling(.throttle, on: webView)
        } else {
            setScheduling(.none, on: webView)
        }
        if let zoom = zoomFactors[id] {
            webView.pageZoom = zoom
        }
        if tab.isSuspended {
            tab.isSuspended = false
            updateTab(tab)
        }
        lastVisible[id] = Date()
        return webView
    }

    private func destroyWebView(for id: UUID) {
        releaseWebView(id, discardChromeCache: true)
        suspendedStates.removeValue(forKey: id)
        suspendedOrder.removeAll { $0 == id }
    }

    private func releaseWebView(_ id: UUID, discardChromeCache: Bool) {
        if let webView = webViews[id] {
            // Leave the window first so WebKit can drop the compositor before
            // the rest of the teardown runs.
            webView.removeFromSuperview()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            if let navigator = objc_getAssociatedObject(webView, &WebViewNavigator.associateKey) as? WebViewNavigator {
                navigator.prepareForClose()
            }
            webView.stopLoading()
            webView.configuration.userContentController.removeAllUserScripts()
            webView.configuration.userContentController.removeAllContentRuleLists()
            findQueue.removeAll { $0.0 === webView }
        }
        webViews.removeValue(forKey: id)
        lastVisible.removeValue(forKey: id)
        leaveOrder.removeAll { $0 == id }
        forgetPageScheduling(id)
        loadStates.removeValue(forKey: id)
        appliedRuleRevision.removeValue(forKey: id)
        titleObservations[id]?.invalidate()
        titleObservations.removeValue(forKey: id)
        urlObservations[id]?.invalidate()
        urlObservations.removeValue(forKey: id)
        if discardChromeCache {
            zoomFactors.removeValue(forKey: id)
            FaviconStore.shared.remove(tabID: id)
        }
    }

    func showLoadError(_ error: Error, in webView: WKWebView, tabID: UUID) {
        let nsError = error as NSError
        let message = nsError.localizedDescription
        let failed = (nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString
            ?? (nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String)
            ?? tab(for: tabID)?.url?.absoluteString
            ?? ""
        let html = """
        <!DOCTYPE html><html><head><meta charset="utf-8"><title>Page unavailable</title>
        <style>
          :root { color-scheme: light dark; }
          body { margin: 0; font: 15px/1.45 -apple-system, BlinkMacSystemFont, sans-serif;
                 background: #f5f5f7; color: #1d1d1f;
                 display: flex; min-height: 100vh; align-items: center; justify-content: center; }
          @media (prefers-color-scheme: dark) {
            body { background: #1c1c1e; color: #f5f5f7; }
          }
          main { max-width: 440px; padding: 32px; }
          h1 { font-size: 22px; font-weight: 600; margin: 0 0 8px; letter-spacing: -0.02em; }
          p { margin: 0 0 12px; opacity: 0.72; }
          code { font: 12px ui-monospace, Menlo, monospace; opacity: 0.85; word-break: break-all; }
          .actions { display: flex; gap: 10px; margin-top: 20px; }
          button {
            appearance: none; border: 0; border-radius: 10px; padding: 9px 14px;
            font: 600 13px -apple-system, BlinkMacSystemFont, sans-serif; cursor: pointer;
          }
          .primary { background: #0f8f8b; color: white; }
          .secondary { background: rgba(120,120,128,0.16); color: inherit; }
          @media (prefers-color-scheme: dark) {
            .primary { background: #7ee0db; color: #123; }
          }
        </style></head><body><main>
          <h1>Can't open this page</h1>
          <p>\(htmlEscape(message))</p>
          <p><code>\(htmlEscape(failed))</code></p>
          <div class="actions">
            <button class="primary" id="retry" type="button">Try again</button>
            <button class="secondary" id="home" type="button">New tab page</button>
          </div>
        </main>
        <script>
          document.getElementById("retry").addEventListener("click", function () {
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.blowtorch) {
              window.webkit.messageHandlers.blowtorch.postMessage("__blowtorch_reload__");
            }
          });
          document.getElementById("home").addEventListener("click", function () {
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.blowtorch) {
              window.webkit.messageHandlers.blowtorch.postMessage("__blowtorch_home__");
            }
          });
        </script>
        </body></html>
        """
        webView.loadHTMLString(html, baseURL: InternalPage.errorBaseURL)
        if var tab = tab(for: tabID) {
            tab.isLoading = false
            tab.title = "Page unavailable"
            updateTab(tab)
        }
    }

    private func htmlEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    func tab(for id: UUID?) -> BrowserTab? {
        guard let id else { return nil }
        return tabs.first { $0.id == id }
    }

    func updateTab(_ tab: BrowserTab) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        guard tabs[index] != tab else { return }
        tabs[index] = tab
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

// MARK: - Load progress
//
// Kept off `BrowserTab` so estimated-progress ticks don't invalidate the tab
// strip, omnibox, or WKWebView representable.

@MainActor
final class TabLoadState: ObservableObject {
    struct Model: Equatable {
        var progress: Double = 0
        var isLoading: Bool = false
    }

    @Published private(set) var model = Model()

    func apply(progress: Double? = nil, isLoading: Bool? = nil) {
        var next = model
        if let progress { next.progress = progress }
        if let isLoading { next.isLoading = isLoading }
        guard next != model else { return }
        model = next
    }
}

/// Hovered-link text. Isolated from `TabManager` so pointer moves don't redraw the tab strip.
@MainActor
final class StatusModel: ObservableObject {
    @Published private(set) var text = ""
    private var lastSet = Date.distantPast

    func set(_ raw: String) {
        let clipped = raw.count > 300 ? String(raw.prefix(300)) : raw
        let next = clipped
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard next != text else { return }
        let now = Date()
        // Empty hides the bubble immediately; other updates are throttled so a
        // page that posts in a loop can't rebuild chrome every frame.
        if !next.isEmpty && now.timeIntervalSince(lastSet) < 0.05 { return }
        lastSet = now
        text = next
    }
}

/// The load the user just committed. Typing in the omnibox does not call this,
/// so no connection is opened before submit.
@MainActor
private func loadSubmittedPage(_ webView: WKWebView, url: URL) {
    var request = URLRequest(url: url)
    request.attribution = .user
    webView.load(request)
}

enum InternalPage {
    static let errorBaseURL = URL(string: "about:blowtorch-error")!

    static func isErrorDocument(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "about" else { return false }
        return url.absoluteString.lowercased().hasPrefix("about:blowtorch-error")
    }
}

/// Page-world bridge shared by every tab web view. One script instance, one handler name.
/// The script only reads the link under the pointer. It must not insert elements or write
/// HTML; that work would run on every page.
enum PageBridge {
    static let statusHandler = "blowtorchStatus"
    /// Middle-click on a link. The body is the link's absolute URL.
    static let linkHandler = "blowtorchLink"

    static let statusScript = WKUserScript(
        source: """
        (function(){
          var last = "";
          function send(value) {
            if (value === last) return;
            last = value;
            try { webkit.messageHandlers.blowtorchStatus.postMessage(value); } catch (e) {}
          }
          addEventListener("mouseover", function(event) {
            var target = event.target;
            var link = target && target.closest ? target.closest("a[href]") : null;
            send(link && link.href ? link.href : "");
          }, true);
          addEventListener("mouseout", function(event) {
            if (!event.relatedTarget) send("");
          }, true);
        })();
        """,
        injectionTime: .atDocumentEnd,
        forMainFrameOnly: true
    )

    /// Opens middle-clicked links in a background tab, like Chromium. Only
    /// anchors with an href are touched; the page's own clicks are left alone.
    static let linkScript = WKUserScript(
        source: """
        (function(){
          addEventListener("auxclick", function(event) {
            if (event.button !== 1 || event.defaultPrevented) return;
            var target = event.target;
            var link = target && target.closest ? target.closest("a[href]") : null;
            if (!link || !link.href) return;
            event.preventDefault();
            try { webkit.messageHandlers.\(linkHandler).postMessage(link.href); } catch (e) {}
          }, true);
        })();
        """,
        injectionTime: .atDocumentEnd,
        forMainFrameOnly: true
    )
}

/// WKWebView observations arrive on the main thread. A `Task` hop on every
/// progress tick allocates and delays the next paint, so stay here when we can.
private func runOnMainActor(_ body: @escaping @MainActor () -> Void) {
    if Thread.isMainThread {
        MainActor.assumeIsolated {
            body()
        }
    } else {
        Task { @MainActor in body() }
    }
}

// MARK: - Navigation delegate

@MainActor
final class WebViewNavigator: NSObject, WKNavigationDelegate, WKUIDelegate {
    static var associateKey: UInt8 = 0

    let tabID: UUID
    weak var tabManager: TabManager?
    private weak var trackedWebView: WKWebView?
    private var progressObservation: NSKeyValueObservation?
    private var lastPublishedProgress: Double = 0
    private var pendingNavigationURL: URL?

    init(tabID: UUID, tabManager: TabManager) {
        self.tabID = tabID
        self.tabManager = tabManager
    }

    func attachProgressObserver(to webView: WKWebView) {
        trackedWebView = webView
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] webView, _ in
            let value = webView.estimatedProgress
            runOnMainActor {
                self?.publishProgress(value)
            }
        }
    }

    func prepareForClose() {
        progressObservation?.invalidate()
        progressObservation = nil
        let controller = trackedWebView?.configuration.userContentController
        controller?.removeScriptMessageHandler(forName: "blowtorch")
        controller?.removeScriptMessageHandler(forName: PageBridge.statusHandler)
        controller?.removeScriptMessageHandler(forName: PageBridge.linkHandler)
        trackedWebView = nil
    }

    /// Start-page search field. Same resolver as the omnibox.
    func openFromStartPage(_ raw: String, in webView: WKWebView) {
        guard case .url(let destination) = LocationResolver.resolve(raw) else { return }
        pendingNavigationURL = destination
        loadSubmittedPage(webView, url: destination)
        mutate { tab in
            tab.url = destination
            tab.isLoading = true
        }
    }

    private func publishProgress(_ value: Double) {
        let clamped = min(max(value, 0), 1)
        // WebKit resets estimatedProgress to 0 at the start of a load. Ignore
        // that dip once we've already shown a higher value for this navigation.
        if clamped + 0.001 < lastPublishedProgress && clamped < 1 {
            return
        }
        let delta = abs(clamped - lastPublishedProgress)
        guard clamped >= 1 || delta >= 0.04 else { return }
        lastPublishedProgress = clamped
        tabManager?.setLoad(progress: clamped, for: tabID)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        // Chrome opens a command-clicked link in a background tab (Shift also
        // switches to it) instead of navigating the current page.
        if navigationAction.navigationType == .linkActivated,
           navigationAction.targetFrame != nil,
           let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https"
        {
            let flags = Self.clickModifierFlags(for: navigationAction)
            if flags.contains(.command) {
                tabManager?.openLinkInNewTab(
                    url: url,
                    from: webView,
                    select: flags.contains(.shift)
                )
                decisionHandler(.cancel)
                return
            }
        }
        // Keep unknown custom schemes inside the app — never bounce to Finder/Launch Services.
        if let scheme = navigationAction.request.url?.scheme?.lowercased(),
           scheme == "blowtorch"
        {
            decisionHandler(.cancel)
            tabManager?.navigate(webView, tabID: tabID, to: "")
            return
        }
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        if isMainFrame, let url = navigationAction.request.url,
           let publicURL = Self.publicURL(from: url) {
            // Remember the destination, then let WebKit start. Publishing here
            // used to rebuild chrome before the policy returned.
            pendingNavigationURL = publicURL
        }
        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        let disposition = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?
            .split(separator: ";", maxSplits: 1)
            .first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let isAttachment = disposition?.caseInsensitiveCompare("attachment") == .orderedSame
        decisionHandler(navigationResponse.canShowMIMEType && !isAttachment ? .allow : .download)
    }

    func webView(
        _ webView: WKWebView,
        navigationAction: WKNavigationAction,
        didBecome download: WKDownload
    ) {
        didBecomeDownload(download, sourceURL: navigationAction.request.url)
    }

    func webView(
        _ webView: WKWebView,
        navigationResponse: WKNavigationResponse,
        didBecome download: WKDownload
    ) {
        didBecomeDownload(download, sourceURL: navigationResponse.response.url)
    }

    private func didBecomeDownload(_ download: WKDownload, sourceURL: URL?) {
        pendingNavigationURL = nil
        lastPublishedProgress = 0
        tabManager?.setLoad(progress: 0, isLoading: false, for: tabID)
        if var tab = tabManager?.tab(for: tabID) {
            tab.isLoading = false
            tabManager?.updateTab(tab)
        }
        let isPrivate = tabManager?.tab(for: tabID)?.isPrivate ?? false
        DownloadManager.shared.begin(download, sourceURL: sourceURL, isPrivate: isPrivate)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        tabManager?.noteNavigationBegan(tabID)
        lastPublishedProgress = 0.05
        tabManager?.setLoad(progress: 0.05, isLoading: true, for: tabID)
        let destination = pendingNavigationURL ?? Self.publicURL(from: webView.url)
        FaviconStore.shared.prepare(tabID: tabID, url: destination)
        tabManager?.status.set("")
        mutate { tab in
            tab.isLoading = true
            tab.canGoBack = webView.canGoBack
            tab.canGoForward = webView.canGoForward
            // Prefer the URL we already accepted in decidePolicy — webView.url is
            // still the previous committed page at provisional start.
            if let pending = pendingNavigationURL {
                tab.url = pending
            } else if let publicURL = Self.publicURL(from: webView.url) {
                tab.url = publicURL
            }
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        let publicURL = Self.publicURL(from: webView.url) ?? pendingNavigationURL
        mutate { tab in
            if let publicURL {
                tab.url = publicURL
            }
            tab.canGoBack = webView.canGoBack
            tab.canGoForward = webView.canGoForward
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let publicURL = Self.publicURL(from: webView.url)
        pendingNavigationURL = nil
        lastPublishedProgress = 1
        tabManager?.setLoad(progress: 1, isLoading: false, for: tabID)
        let pageTitle = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        mutate { tab in
            tab.isLoading = false
            if publicURL == nil {
                // Keep the failed URL while the about: error page is up so Retry works.
                if pageTitle == "Page unavailable" {
                    tab.title = pageTitle
                } else {
                    tab.title = pageTitle.isEmpty ? "New Tab" : pageTitle
                    tab.url = nil
                }
            } else {
                tab.title = pageTitle.isEmpty ? (publicURL?.host ?? "Tab") : pageTitle
                tab.url = publicURL
            }
            tab.canGoBack = webView.canGoBack
            tab.canGoForward = webView.canGoForward
        }
        tabManager?.noteNavigationFinished(tabID)
        if let publicURL {
            let iconURL = publicURL
            let recordedTitle = pageTitle
            Task { @MainActor [weak self, weak webView] in
                await Task.yield()
                guard let self else { return }
                let privateTab = self.tabManager?.tab(for: self.tabID)?.isPrivate ?? true
                SessionHistory.shared.record(url: iconURL, title: recordedTitle, isPrivate: privateTab)
                guard let webView, Self.publicURL(from: webView.url) == iconURL else { return }
                FaviconStore.shared.noteFinished(
                    tabID: self.tabID,
                    url: iconURL,
                    webView: webView,
                    isPrivate: privateTab
                )
            }
        } else if pageTitle != "Page unavailable" {
            FaviconStore.shared.remove(tabID: tabID)
            // The new-tab load commits after the field exists and steals first responder.
            // Put typing back in the address field.
            if tabManager?.activeTabID == tabID {
                NotificationCenter.default.post(name: .blowtorchFocusLocationBar, object: tabManager)
            }
        }
        tabManager?.settleBackgroundTab(tabID)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            tabManager?.noteNavigationFinished(tabID)
            return
        }
        pendingNavigationURL = nil
        lastPublishedProgress = 0
        tabManager?.setLoad(progress: 0, isLoading: false, for: tabID)
        tabManager?.showLoadError(error, in: webView, tabID: tabID)
        tabManager?.noteNavigationFinished(tabID)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        // Cancelled navigations (-999) fire this on every stop / redirect. Don't
        // treat them as a failed load or the stop button flickers.
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            tabManager?.noteNavigationFinished(tabID)
            return
        }
        pendingNavigationURL = nil
        lastPublishedProgress = 0
        tabManager?.setLoad(progress: 0, isLoading: false, for: tabID)
        tabManager?.showLoadError(error, in: webView, tabID: tabID)
        tabManager?.noteNavigationFinished(tabID)
    }

    // MARK: - UI delegate (popups + dialogs)

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let flags = Self.clickModifierFlags(for: navigationAction)
        // ⌘-clicking a `target=_blank` link (or a JS `window.open` from a click
        // handler) should still open in the background rather than steal focus.
        if let url = navigationAction.request.url, flags.contains(.command) {
            tabManager?.openLinkInNewTab(
                url: url,
                from: webView,
                select: flags.contains(.shift),
                configuration: configuration
            )
            return nil
        }
        return tabManager?.openSpawnedTab(
            configuration: configuration,
            requestURL: navigationAction.request.url,
            from: webView
        )
    }

    /// Modifier keys for a click that is opening a page.
    ///
    /// `WKNavigationAction` usually reports them for a link activation, but a
    /// `window.open` issued from a click handler can arrive with an empty set.
    /// In that case, fall back to the modifier state at callback time.
    private static func clickModifierFlags(for action: WKNavigationAction) -> NSEvent.ModifierFlags {
        let ignored: NSEvent.ModifierFlags = [.capsLock, .numericPad, .function]
        let reported = action.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting(ignored)
        if !reported.isEmpty { return reported }
        return NSEvent.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting(ignored)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        presentDialog(
            host: frame.request.url?.host,
            message: message,
            webView: webView,
            confirm: false,
            prompt: nil,
            defaultText: nil
        ) { _ in completionHandler() }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        presentDialog(
            host: frame.request.url?.host,
            message: message,
            webView: webView,
            confirm: true,
            prompt: nil,
            defaultText: nil
        ) { accepted in completionHandler(accepted != nil) }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        presentDialog(
            host: frame.request.url?.host,
            message: prompt,
            webView: webView,
            confirm: true,
            prompt: true,
            defaultText: defaultText
        ) { completionHandler($0) }
    }

    private func presentDialog(
        host: String?,
        message: String,
        webView: WKWebView,
        confirm: Bool,
        prompt: Bool?,
        defaultText: String?,
        completion: @escaping (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = host ?? "JavaScript"
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        if confirm {
            alert.addButton(withTitle: "Cancel")
        }
        var field: NSTextField?
        if prompt != nil {
            let input = NSTextField(string: defaultText ?? "")
            input.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
            alert.accessoryView = input
            field = input
        }

        let finish: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertFirstButtonReturn {
                completion(field?.stringValue ?? "")
            } else {
                completion(nil)
            }
        }

        if let window = webView.window ?? NSApp.keyWindow {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    static func publicURL(from url: URL?) -> URL? {
        guard let url else { return nil }
        let scheme = url.scheme?.lowercased()
        if scheme == "about" || scheme == "blowtorch" { return nil }
        if StartPage.isResourceURL(url) { return nil }
        return url
    }

    private func mutate(_ body: (inout BrowserTab) -> Void) {
        guard let tabManager,
              let index = tabManager.tabs.firstIndex(where: { $0.id == tabID }) else { return }
        var tab = tabManager.tabs[index]
        body(&tab)
        tabManager.updateTab(tab)
    }
}

extension WebViewNavigator: WKScriptMessageHandler {
    nonisolated func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        // WebKit delivers this on the main thread. Read the message here; it is
        // not safe to touch after the callback returns.
        let snapshot = MainActor.assumeIsolated { () -> (String, String?, Bool, WKWebView?, URL?) in
            (
                message.name,
                message.body as? String,
                message.frameInfo.isMainFrame,
                message.webView,
                message.frameInfo.request.url
            )
        }
        let name = snapshot.0
        let body = snapshot.1
        let isMainFrame = snapshot.2
        let webView = snapshot.3
        let frameURL = snapshot.4
        if name == PageBridge.statusHandler {
            let text = body ?? ""
            Task { @MainActor in
                guard isMainFrame else { return }
                self.tabManager?.status.set(text)
                // Hovering a link is a strong signal it will be clicked next.
                NavigationPreheat.shared.expect(text)
            }
            return
        }
        if name == PageBridge.linkHandler {
            let href = body
            Task { @MainActor in
                guard isMainFrame,
                      let webView,
                      let href,
                      let url = URL(string: href),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https"
                else { return }
                // Chromium opens a middle-clicked link in the background.
                self.tabManager?.openLinkInNewTab(url: url, from: webView, select: false)
            }
            return
        }
        guard name == "blowtorch", let query = body else { return }
        Task { @MainActor in
            guard let webView, isMainFrame else { return }
            // An about:blank iframe used to pass the old allowlist and could
            // navigate the top web view. Only the start page and our error document.
            let pageURL = frameURL ?? webView.url
            guard let pageURL else { return }
            let allowed = StartPage.isResourceURL(pageURL) || InternalPage.isErrorDocument(pageURL)
            guard allowed else { return }

            // Cmd-click / middle-click on a start-page shortcut. The error page
            // cannot open tabs this way.
            if query.hasPrefix(StartPage.newTabPrefix) {
                guard StartPage.isResourceURL(pageURL) else { return }
                let raw = String(query.dropFirst(StartPage.newTabPrefix.count))
                guard case .url(let destination) = LocationResolver.resolve(raw) else { return }
                let isPrivate = self.tabManager?.tab(for: self.tabID)?.isPrivate ?? false
                self.tabManager?.newTab(privateBrowsing: isPrivate, url: destination, focusOmnibox: false)
                return
            }

            switch query {
            case "__blowtorch_reload__":
                if let failed = self.tabManager?.tabs.first(where: { $0.id == self.tabID })?.url {
                    self.pendingNavigationURL = failed
                    loadSubmittedPage(webView, url: failed)
                    self.mutate { tab in
                        tab.isLoading = true
                        tab.url = failed
                    }
                } else {
                    self.tabManager?.reload()
                }
            case "__blowtorch_home__":
                self.tabManager?.navigate(webView, tabID: self.tabID, to: "")
            default:
                self.openFromStartPage(query, in: webView)
            }
        }
    }
}
