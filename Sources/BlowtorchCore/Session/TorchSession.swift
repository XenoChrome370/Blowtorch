import AppKit
import BlowtorchProtocol
import Foundation
import WebKit

public struct NavigationTiming: Equatable, Sendable {
    public var dnsMs: Int
    public var connectMs: Int
    public var tlsMs: Int
    public var ttfbMs: Int
    public var textMs: Int
    public var domReadyMs: Int
    public var settledMs: Int

    public init(
        dnsMs: Int = 0,
        connectMs: Int = 0,
        tlsMs: Int = 0,
        ttfbMs: Int = 0,
        textMs: Int = 0,
        domReadyMs: Int = 0,
        settledMs: Int = 0
    ) {
        self.dnsMs = dnsMs
        self.connectMs = connectMs
        self.tlsMs = tlsMs
        self.ttfbMs = ttfbMs
        self.textMs = textMs
        self.domReadyMs = domReadyMs
        self.settledMs = settledMs
    }

    /// Serialize the phases. When `unreachedAsNull` is set (a navigation that
    /// failed before completing), a phase still at its zero sentinel becomes
    /// `null` so an agent sees "unknown" rather than "instant".
    public func jsonObject(unreachedAsNull: Bool = false) -> JSONObject {
        [
            "dns_ms": phase(dnsMs, unreachedAsNull),
            "connect_ms": phase(connectMs, unreachedAsNull),
            "tls_ms": phase(tlsMs, unreachedAsNull),
            "ttfb_ms": phase(ttfbMs, unreachedAsNull),
            "text_ms": phase(textMs, unreachedAsNull),
            "dom_ready_ms": phase(domReadyMs, unreachedAsNull),
            "settled_ms": phase(settledMs, unreachedAsNull),
        ]
    }

    private func phase(_ milliseconds: Int, _ unreachedAsNull: Bool) -> JSONValue {
        unreachedAsNull && milliseconds == 0 ? .null : .int(milliseconds)
    }
}

public enum PageFailure: Equatable, Sendable {
    case timeout
    case transport(String)
    case http(status: Int)
}

public struct IgniteOutcome: Equatable, Sendable {
    public var sessionID: String
    public var url: String
    public var title: String
    public var status: Int?
    public var timing: NavigationTiming
    public var failure: PageFailure?

    public init(
        sessionID: String,
        url: String,
        title: String,
        status: Int?,
        timing: NavigationTiming,
        failure: PageFailure?
    ) {
        self.sessionID = sessionID
        self.url = url
        self.title = title
        self.status = status
        self.timing = timing
        self.failure = failure
    }
}

/// The result of one `spark` call. `value` is whatever JSON the expression
/// produced; `timedOut` means the daemon stopped waiting, not that the page did.
public struct SparkOutcome: Equatable, Sendable {
    public var value: JSONValue
    public var type: String
    public var durationMs: Int
    public var timedOut: Bool
    public var error: String?

    public init(
        value: JSONValue,
        type: String,
        durationMs: Int,
        timedOut: Bool = false,
        error: String? = nil
    ) {
        self.value = value
        self.type = type
        self.durationMs = durationMs
        self.timedOut = timedOut
        self.error = error
    }

    public var jsonObject: JSONObject {
        var fields: JSONObject = [
            "value": value,
            "type": .string(type),
            "duration_ms": .int(durationMs),
            "timed_out": .bool(timedOut),
        ]
        if let error { fields["error"] = .string(error) }
        return fields
    }
}

/// Exactly-one race for a single `spark` call. Both tasks retain the race weakly;
/// the race owns the tasks only while it is pending, then cancels and drops them.
@MainActor
final class SparkRace {
    private let continuation: CheckedContinuation<SparkOutcome, Never>
    private(set) var isFinished = false
    private var evaluationTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    var onFinish: (() -> Void)?

    init(continuation: CheckedContinuation<SparkOutcome, Never>) {
        self.continuation = continuation
    }

    func start(
        timeout: TimeInterval,
        evaluate: @escaping @MainActor () async -> SparkOutcome,
        timeoutOutcome: @escaping @MainActor () -> SparkOutcome
    ) {
        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard let self, !self.isFinished, !Task.isCancelled else { return }
            self.finish(timeoutOutcome())
        }
        evaluationTask = Task { @MainActor [weak self] in
            guard let self, !self.isFinished, !Task.isCancelled else { return }
            let outcome = await evaluate()
            guard !Task.isCancelled else { return }
            self.finish(outcome)
        }
    }

    func cancel() {
        finish(SparkOutcome(
            value: .null,
            type: "cancelled",
            durationMs: 0,
            timedOut: false,
            error: "spark cancelled"
        ))
    }

    private func finish(_ outcome: SparkOutcome) {
        guard !isFinished else { return }
        isFinished = true
        evaluationTask?.cancel()
        evaluationTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        let onFinish = onFinish
        self.onFinish = nil
        onFinish?()
        continuation.resume(returning: outcome)
    }
}

/// One off-screen page. The `WKWebView` lives in a borderless window that is
/// never ordered on screen, so WebKit still gets the host it expects while
/// nothing is composited to a display.
@MainActor
public final class TorchSession: NSObject {
    public let id: String
    public let webView: WKWebView
    public let privateBrowsing: Bool
    public let nozzleName: String
    public let blue: Bool
    public let nozzle: NozzleIdentity?
    public let createdAt: Date

    public private(set) var lastActionAt: Date
    public private(set) var title: String = ""
    public private(set) var currentURL: URL?
    public private(set) var status: Int?
    public private(set) var lastTiming: NavigationTiming?
    public private(set) var lastFailure: PageFailure?
    public private(set) var lastRequestHeaders: [String: String] = [:]
    public private(set) var lastResponseHeaders: [String: String] = [:]
    public private(set) var lastActionBlock: String?
    /// Block ids the most recent extraction marked sensitive. Only the set is
    /// retained, not a second copy of the page model.
    public private(set) var sensitiveBlocks: Set<String> = []
    public private(set) var lastBeamHash: String?
    public private(set) var lastNetworkTiming: NetworkTiming?
    /// Where the current document came from: "network", "mock", or "ember".
    public private(set) var lastDocumentSource: String = "network"

    /// Refractory / Flue state attached by the daemon after construction.
    public var ceilings: TemperCeilings
    public var flueHeaders: [String: String] = [:]
    public var flueMocks: [FlueMock] = []
    public var downloadAllow: Set<String> = []
    public var ignoreRobots: Bool = false

    private let window: NSWindow
    private var continuation: CheckedContinuation<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var didFinishLoading = false
    private var pendingStatus: Int?
    private var navigationStartedAt = Date()
    private var pendingUploadFiles: [URL]?
    var sparkRaces: [SparkRace] = []
    /// Replaceable in tests to model WebKit work that outlives task cancellation.
    var sparkJavaScriptEvaluator: @MainActor (WKWebView, String) async throws -> Any? = {
        webView, script in
        try await webView.evaluateJavaScript(script)
    }

    public init(
        id: String,
        url: URL,
        privateBrowsing: Bool,
        blockAds: Bool,
        contentRules: ContentRuleStore,
        nozzle: NozzleIdentity? = nil,
        nozzleName: String = "default",
        blue: Bool = false,
        ceilings: TemperCeilings = TemperCeilings(),
        diagnosticsHook: Bool = true
    ) {
        self.id = id
        self.privateBrowsing = privateBrowsing
        self.nozzle = nozzle
        self.nozzleName = nozzleName
        self.blue = blue || (nozzle?.blue ?? false)
        self.ceilings = ceilings
        self.createdAt = Date()
        self.lastActionAt = Date()
        self.currentURL = url

        let configuration = PageConfiguration.makeConfiguration(
            privateBrowsing: privateBrowsing,
            nozzle: nozzle,
            blue: blue || (nozzle?.blue ?? false),
            diagnosticsHook: diagnosticsHook
        )
        if blockAds {
            contentRules.apply(to: configuration.userContentController)
        }
        self.webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 1280, height: 800),
            configuration: configuration
        )
        self.window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 1280, height: 800),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        super.init()

        PageConfiguration.tune(webView)
        if let customUserAgent = nozzle?.userAgent, !customUserAgent.isEmpty {
            webView.customUserAgent = customUserAgent
        }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.alphaValue = 0
        window.contentView = webView
        window.orderOut(nil)
    }

    /// Navigates and waits for the main frame to finish, fail, or time out.
    public func load(
        _ url: URL,
        timeout: TimeInterval,
        preheat: Bool
    ) async -> IgniteOutcome {
        currentURL = url
        lastDocumentSource = "network"
        title = ""
        status = nil
        NavigationPreheat.shared.expect(url, enabled: preheat)
        beginNavigation(timeout: timeout)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.continuation = continuation
            webView.load(URLRequest(url: url))
        }

        await finalizeNavigation()
        return currentOutcome(fallbackURL: url)
    }

    // MARK: - Agent surface

    public enum NavigationDirection {
        case back
        case forward
        case reload
        case goto(URL)
    }

    public struct PageActionResult: Equatable, Sendable {
        public var result: String
        public var url: String
        public var title: String
        public var navigated: Bool
        /// True when the action wrote to a field the page exposes as secret.
        /// Callers must not echo the written text.
        public var sensitive: Bool

        public init(
            result: String,
            url: String,
            title: String,
            navigated: Bool,
            sensitive: Bool = false
        ) {
            self.result = result
            self.url = url
            self.title = title
            self.navigated = navigated
            self.sensitive = sensitive
        }

        public var jsonObject: JSONObject {
            var object: JSONObject = [
                "result": .string(result),
                "url": .string(url),
                "title": .string(title),
                "navigated": .bool(navigated),
            ]
            if sensitive { object["sensitive"] = .bool(true) }
            return object
        }
    }

    /// Move an existing session without a new ignite. Returns nil when the
    /// history has nothing to move to.
    public func navigate(_ direction: NavigationDirection, timeout: TimeInterval) async -> IgniteOutcome? {
        switch direction {
        case .back:
            guard webView.canGoBack else { return nil }
        case .forward:
            guard webView.canGoForward else { return nil }
        case .reload:
            break
        case .goto(let url):
            currentURL = url
            NavigationPreheat.shared.expect(url, enabled: true)
        }

        lastDocumentSource = "network"
        beginNavigation(timeout: timeout)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.continuation = continuation
            switch direction {
            case .back: webView.goBack()
            case .forward: webView.goForward()
            case .reload: webView.reload()
            case .goto(let url): webView.load(URLRequest(url: url))
            }
        }
        await finalizeNavigation()
        return currentOutcome()
    }

    /// Walk the DOM, assign stable block ids, and stamp them so later actions
    /// can address `bN` directly.
    public func extractBeam() async -> BeamDocument {
        guard let (nodes, forms, html) = await BeamExtractor.walk(webView) else { return .empty }
        let document = BeamDocument.assemble(nodes, forms: forms, html: html)
        let map = Dictionary(uniqueKeysWithValues: document.blocks.map { ($0.key, $0.id) })
        _ = try? await webView.evaluateJavaScript(PageScript.stamp(map))
        sensitiveBlocks = Set(document.blocks.filter { $0.sensitive == true }.map(\.id))
        lastBeamHash = document.contentHash
        return document
    }

    /// Whether the last extraction marked this block as carrying a secret. Fails
    /// closed: an unknown block is not treated as sensitive, but a `fill` on a
    /// password field re-extracts when no metadata is available.
    public func isSensitiveBlock(_ block: String) -> Bool {
        sensitiveBlocks.contains(block)
    }

    public func click(_ block: String) async -> PageActionResult {
        let before = webView.url
        let result = await perform(PageScript.click(block))
        await settle()
        return actionResult(result, before: before)
    }

    public func fill(_ block: String, text: String) async -> PageActionResult {
        let before = webView.url
        let result = await perform(PageScript.fill(block, text: text))
        await settle()
        return actionResult(result, before: before)
    }

    public func select(_ block: String, option: String) async -> PageActionResult {
        let before = webView.url
        let result = await perform(PageScript.select(block, option: option))
        await settle()
        return actionResult(result, before: before)
    }

    public func press(_ key: String, block: String?) async -> PageActionResult {
        let before = webView.url
        let result = await perform(PageScript.press(key: key, blockID: block))
        await settle()
        return actionResult(result, before: before)
    }

    /// Attach local files to a file input. WebKit asks its UI delegate for the
    /// selected URLs; we answer that request with the paths the agent named.
    public func upload(_ block: String, files: [URL]) async -> PageActionResult {
        let before = webView.url
        pendingUploadFiles = files
        let result = await perform(PageScript.upload(block))
        if result != "ok" {
            pendingUploadFiles = nil
            return actionResult(result, before: before)
        }
        let deadline = Date().addingTimeInterval(3)
        while pendingUploadFiles != nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let delivered = pendingUploadFiles == nil
        pendingUploadFiles = nil
        await settle(timeout: 1)
        return actionResult(delivered ? "ok" : "panel-timeout", before: before)
    }

    /// PNG bytes for `bt look`. Never inlined in a response; written to disk by
    /// the daemon.
    public func snapshot(fullWidth: Bool) async -> (data: Data, width: Int, height: Int)? {
        let configuration = WKSnapshotConfiguration()
        configuration.rect = webView.bounds
        if fullWidth,
           let value = try? await webView.evaluateJavaScript("document.documentElement.scrollWidth"),
           let width = value as? NSNumber
        {
            configuration.snapshotWidth = width
        }
        return await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: configuration) { image, _ in
                guard let image,
                      let tiff = image.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let data = rep.representation(using: .png, properties: [:])
                else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: (data, rep.pixelsWide, rep.pixelsHigh))
            }
        }
    }

    // MARK: - Spark, storage, cookies

    /// Evaluate one expression. The wall-clock cap races the evaluation, so the
    /// daemon always answers. WebKit work cannot be preempted; the evaluator
    /// retains only its WebView so the session can be released after the race.
    public func spark(
        _ expression: String,
        allowNet: Bool,
        timeout: TimeInterval
    ) async -> SparkOutcome {
        let started = Date()
        let script = PageScript.spark(expression, allowNet: allowNet)
        let cap = min(max(timeout, 0.001), 300)
        let webView = self.webView
        let evaluateJavaScript = sparkJavaScriptEvaluator

        return await withCheckedContinuation { continuation in
            let race = SparkRace(continuation: continuation)
            sparkRaces.append(race)
            race.onFinish = { [weak self, weak race] in
                guard let self, let race else { return }
                self.sparkRaces.removeAll { $0 === race }
            }
            race.start(
                timeout: cap,
                evaluate: { [webView, evaluateJavaScript] in
                    guard !Task.isCancelled else {
                        return SparkOutcome(
                            value: .null,
                            type: "cancelled",
                            durationMs: 0,
                            timedOut: false,
                            error: "spark cancelled"
                        )
                    }
                    let raw = try? await evaluateJavaScript(webView, script)
                    let elapsed = Int((Date().timeIntervalSince(started) * 1000).rounded())
                    let text = raw as? String ?? "{}"
                    let parsed = (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)))?.objectValue ?? [:]
                    let type = parsed["type"]?.stringValue ?? "unknown"
                    let value = parsed["value"] ?? .null
                    let error = parsed["error"]?.stringValue
                    let failed = type == "error"
                    return SparkOutcome(
                        value: value,
                        type: type,
                        durationMs: elapsed,
                        timedOut: false,
                        error: failed ? (error ?? "the expression threw") : error
                    )
                },
                timeoutOutcome: {
                    SparkOutcome(
                        value: .null,
                        type: "timeout",
                        durationMs: Int((cap * 1000).rounded()),
                        timedOut: true,
                        error: "spark exceeded \(Int(cap * 1000)) ms"
                    )
                }
            )
        }
    }

    public func documentHTML() async -> String {
        let value = try? await webView.evaluateJavaScript(
            "document.documentElement ? document.documentElement.outerHTML : ''"
        )
        return value as? String ?? ""
    }

    /// Bounded page diagnostics from public WebKit/DOM interfaces. Returns nil
    /// when the page cannot be evaluated at all.
    public func diagnostics() async -> JSONObject? {
        guard let raw = try? await webView.evaluateJavaScript(PageScript.diagnostics()) as? String,
              let data = raw.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        return value.objectValue
    }

    public var isLoading: Bool { webView.isLoading }
    public var canGoBack: Bool { webView.canGoBack }
    public var canGoForward: Bool { webView.canGoForward }

    // MARK: - Flicker, Quench, Flue, Timing

    /// The validators the last response carried, for Flicker's cheap pre-check.
    public var validators: HttpValidators { HttpValidators(headers: lastResponseHeaders) }

    public func recordAction(_ block: String?) {
        lastActionBlock = block
    }

    /// The last navigation as an `IgniteOutcome`, for callers that loaded HTML
    /// directly (thaw and Flue mocks).
    public var outcome: IgniteOutcome { currentOutcome() }

    public func recordNetworkTiming(_ timing: NetworkTiming?) {
        guard let timing else { return }
        lastNetworkTiming = timing
        var current = lastTiming ?? NavigationTiming()
        current.dnsMs = timing.dnsMs
        current.connectMs = timing.connectMs
        current.tlsMs = timing.tlsMs
        if timing.ttfbMs > 0 { current.ttfbMs = timing.ttfbMs }
        lastTiming = current
    }

    public var flameTiming: FlameTiming {
        FlameTiming(navigation: lastTiming ?? NavigationTiming(), network: lastNetworkTiming)
    }

    /// Load HTML with a base URL, used by thaw and for Flue mocks.
    public func loadHTML(_ html: String, baseURL: URL, timeout: TimeInterval) async {
        currentURL = baseURL
        lastDocumentSource = "mock"
        title = ""
        status = nil
        beginNavigation(timeout: timeout)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.continuation = continuation
            webView.loadHTMLString(html, baseURL: baseURL)
        }
        await finalizeNavigation()
    }

    public struct QuenchCapture: Sendable {
        public var html: String
        public var controls: [QuenchControl]
        public var scrollX: Double
        public var scrollY: Double
    }

    public func captureQuench() async -> QuenchCapture {
        let html = await documentHTML()
        guard let raw = try? await webView.evaluateJavaScript(PageScript.quenchCapture()) as? String,
              let data = raw.data(using: .utf8),
              let object = try? JSONDecoder().decode(JSONValue.self, from: data).objectValue
        else {
            return QuenchCapture(html: html, controls: [], scrollX: 0, scrollY: 0)
        }
        let controls = (object["controls"]?.arrayValue ?? []).compactMap { value -> QuenchControl? in
            guard let entry = value.objectValue else { return nil }
            return QuenchControl(
                type: entry["type"]?.stringValue ?? "text",
                value: entry["value"]?.stringValue ?? "",
                checked: entry["checked"]?.boolValue ?? false
            )
        }
        return QuenchCapture(
            html: html,
            controls: controls,
            scrollX: object["scrollX"]?.doubleValue ?? 0,
            scrollY: object["scrollY"]?.doubleValue ?? 0
        )
    }

    public func restoreQuench(_ snapshot: QuenchSnapshot) async {
        if !snapshot.html.isEmpty, let base = URL(string: snapshot.url) {
            await loadHTML(snapshot.html, baseURL: base, timeout: 20)
        }
        await applyQuenchState(snapshot)
    }

    /// Restore form state and scroll onto whatever document is loaded.
    public func applyQuenchState(_ snapshot: QuenchSnapshot) async {
        let script = PageScript.quenchRestore(
            snapshot.controls,
            scrollX: snapshot.scrollX,
            scrollY: snapshot.scrollY
        )
        _ = try? await webView.evaluateJavaScript(script)
    }

    public func historySnapshot() -> (urls: [String], index: Int) {
        let list = webView.backForwardList
        var urls = list.backList.map { $0.url.absoluteString }
        let index = urls.count
        urls.append(list.currentItem?.url.absoluteString
            ?? webView.url?.absoluteString
            ?? currentURL?.absoluteString
            ?? "")
        urls.append(contentsOf: list.forwardList.map { $0.url.absoluteString })
        return (urls, index)
    }

    /// Compile a Flue block list and attach it to this page's content rules.
    public func applyBlockRule(_ json: String) async -> Bool {
        guard json != "[]" else { return true }
        let identifier = "app.blowtorch.flue." + ContentHash.hex(json)
        let store = WKContentRuleListStore.default()
        let list: WKContentRuleList? = await withCheckedContinuation { continuation in
            guard let store else {
                continuation.resume(returning: nil)
                return
            }
            store.lookUpContentRuleList(forIdentifier: identifier) { cached, _ in
                if let cached {
                    continuation.resume(returning: cached)
                } else {
                    store.compileContentRuleList(
                        forIdentifier: identifier,
                        encodedContentRuleList: json
                    ) { compiled, _ in
                        continuation.resume(returning: compiled)
                    }
                }
            }
        }
        guard let list else { return false }
        webView.configuration.userContentController.add(list)
        return true
    }

    /// The identity's user agent, or WebKit's default when unset.
    public var userAgent: String? {
        if let custom = webView.customUserAgent, !custom.isEmpty { return custom }
        if let configured = nozzle?.userAgent, !configured.isEmpty { return configured }
        return nil
    }

    public var dataStore: WKWebsiteDataStore { webView.configuration.websiteDataStore }

    public func allCookies() async -> [HTTPCookie] {
        await CookieJar.all(in: dataStore)
    }

    public func setCookie(_ cookie: HTTPCookie) async {
        await CookieJar.set(cookie, in: dataStore)
    }

    public func deleteCookie(_ cookie: HTTPCookie) async {
        await CookieJar.delete(cookie, in: dataStore)
    }

    public func storageList(_ area: String) async -> [String: String] {
        guard let value = try? await webView.evaluateJavaScript(PageScript.storageList(area)) as? String,
              let data = value.data(using: .utf8),
              let object = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return object
    }

    public func storageGet(_ area: String, key: String) async -> (found: Bool, value: String?) {
        guard let value = try? await webView.evaluateJavaScript(
            PageScript.storageGet(area, key: key)
        ) as? String,
            let data = value.data(using: .utf8),
            let object = try? JSONDecoder().decode(JSONValue.self, from: data).objectValue
        else { return (false, nil) }
        return (object["found"]?.boolValue ?? false, object["value"]?.stringValue)
    }

    public func storageSet(_ area: String, key: String, value: String) async -> Bool {
        let result = try? await webView.evaluateJavaScript(
            PageScript.storageSet(area, key: key, value: value)
        ) as? String
        return result == "ok"
    }

    public func storageDelete(_ area: String, key: String) async -> String {
        let result = try? await webView.evaluateJavaScript(
            PageScript.storageDelete(area, key: key)
        ) as? String
        return result ?? "error"
    }

    // MARK: - Navigation helpers

    private func beginNavigation(timeout: TimeInterval) {
        // A caller must never be left awaiting a continuation that has been
        // replaced by a newer navigation.
        if continuation != nil {
            finish(failure: .transport("navigation superseded by a newer request"))
        }

        lastActionAt = Date()
        lastFailure = nil
        didFinishLoading = false
        pendingStatus = nil
        title = ""
        status = nil
        lastTiming = nil
        lastNetworkTiming = nil
        lastBeamHash = nil
        sensitiveBlocks.removeAll()
        lastRequestHeaders = [:]
        lastResponseHeaders = [:]
        navigationStartedAt = Date()

        if let timeoutTask { timeoutTask.cancel() }
        let bounded = min(max(timeout, 0.1), 86_400)
        timeoutTask = Task { [weak self] in
            let nanoseconds = UInt64(bounded * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.finish(failure: .timeout)
            }
        }
    }

    private func finalizeNavigation() async {
        if title.isEmpty, lastFailure == nil {
            if let value = try? await webView.evaluateJavaScript("document.title"),
               let string = value as? String
            {
                title = string.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if title.isEmpty, let host = (webView.url ?? currentURL)?.host {
            title = host
        }
        if lastFailure == nil {
            await captureNavigationTiming()
        }
        if lastTiming == nil {
            lastTiming = NavigationTiming()
        }
    }

    /// Read the real navigation phases from the page's Performance Timeline.
    /// This describes the document WebKit loaded instead of issuing a second
    /// out-of-band request for the same numbers.
    private func captureNavigationTiming() async {
        guard lastDocumentSource == "network" else { return }
        guard let raw = try? await webView.evaluateJavaScript(PageScript.navigationTiming()) as? String,
              let data = raw.data(using: .utf8),
              let object = try? JSONDecoder().decode(JSONValue.self, from: data).objectValue
        else { return }

        var timing = lastTiming ?? NavigationTiming()
        guard object["ttfb_ms"] != nil else { return }
        timing.dnsMs = object["dns_ms"]?.intValue ?? 0
        timing.connectMs = object["connect_ms"]?.intValue ?? 0
        timing.tlsMs = object["tls_ms"]?.intValue ?? 0
        timing.ttfbMs = object["ttfb_ms"]?.intValue ?? 0
        lastTiming = timing
    }

    private func currentOutcome(fallbackURL: URL? = nil) -> IgniteOutcome {
        let finalURL = (webView.url ?? currentURL ?? fallbackURL)?.absoluteString ?? ""
        return IgniteOutcome(
            sessionID: id,
            url: finalURL,
            title: title,
            status: status,
            timing: lastTiming ?? NavigationTiming(),
            failure: lastFailure
        )
    }

    private func perform(_ script: String) async -> String {
        do {
            let value = try await webView.evaluateJavaScript(script)
            return value as? String ?? "ok"
        } catch {
            return "error"
        }
    }

    /// Give a click or key press a moment to start and finish any navigation it
    /// triggers. Extraction is deliberately not attempted while loading.
    private func settle(timeout: TimeInterval = 2) async {
        lastActionAt = Date()
        try? await Task.sleep(nanoseconds: 80_000_000)
        let deadline = Date().addingTimeInterval(timeout)
        while webView.isLoading, Date() < deadline {
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        try? await Task.sleep(nanoseconds: 60_000_000)
    }

    private func actionResult(_ result: String, before: URL?) -> PageActionResult {
        let after = webView.url
        let sensitive = result == "ok-sensitive"
        return PageActionResult(
            result: sensitive ? "ok" : result,
            url: after?.absoluteString ?? "",
            title: webView.title ?? title,
            navigated: before != after,
            sensitive: sensitive
        )
    }

    public func teardown() {
        timeoutTask?.cancel()
        timeoutTask = nil
        let races = sparkRaces
        sparkRaces.removeAll()
        for race in races { race.cancel() }
        didFinishLoading = true
        pendingUploadFiles = nil
        if let continuation {
            self.continuation = nil
            continuation.resume()
        }
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.removeAllContentRuleLists()
        webView.removeFromSuperview()
        window.contentView = nil
        window.orderOut(nil)
        window.close()
    }

    public var summary: JSONObject {
        let fields: JSONObject = [
            "id": .string(id),
            "url": .string((webView.url ?? currentURL)?.absoluteString ?? ""),
            "title": .string(title),
            "age_seconds": .double(max(0, Date().timeIntervalSince(createdAt))),
            "last_action_seconds_ago": .double(max(0, Date().timeIntervalSince(lastActionAt))),
            "rss_bytes": .null,
            "physical_footprint_bytes": .null,
            "rss_measurement_scope": .string("per-session attribution unavailable"),
            "private": .bool(privateBrowsing),
            "nozzle": .string(nozzleName),
            "blue": .bool(blue),
            "status": status.map(JSONValue.int) ?? .null,
            "last_action_block": lastActionBlock.map(JSONValue.string) ?? .null,
            "ceilings": .object(ceilings.jsonObject),
        ]
        return fields
    }

    // MARK: - Navigation completion

    private func finish(failure: PageFailure?) {
        guard !didFinishLoading else { return }
        didFinishLoading = true
        lastActionAt = Date()
        timeoutTask?.cancel()
        timeoutTask = nil
        if let failure {
            lastFailure = failure
            if case .timeout = failure {
                webView.stopLoading()
            }
        } else if let pendingStatus, pendingStatus >= 400 {
            lastFailure = .http(status: pendingStatus)
        }
        let elapsed = Int((Date().timeIntervalSince(navigationStartedAt) * 1000).rounded())
        var timing = lastTiming ?? NavigationTiming()
        // `settled_ms` doubles as the wall clock for a failed navigation, but
        // do not fabricate text/first-byte phases that never happened. They
        // stay at the zero sentinel and serialize as `null`.
        timing.settledMs = elapsed
        if lastFailure == nil {
            timing.textMs = elapsed
            if timing.ttfbMs == 0 { timing.ttfbMs = elapsed }
        }
        lastTiming = timing
        title = webView.title ?? title
        currentURL = webView.url ?? currentURL
        if let continuation {
            self.continuation = nil
            continuation.resume()
        }
    }
}

extension TorchSession: WKUIDelegate {
    public func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        guard let files = pendingUploadFiles else {
            completionHandler(nil)
            return
        }
        pendingUploadFiles = nil
        completionHandler(files)
    }
}

extension TorchSession: WKNavigationDelegate {
    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        lastActionAt = Date()
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        let elapsed = Int((Date().timeIntervalSince(navigationStartedAt) * 1000).rounded())
        var timing = lastTiming ?? NavigationTiming()
        timing.domReadyMs = elapsed
        if timing.ttfbMs == 0 { timing.ttfbMs = elapsed }
        lastTiming = timing
        currentURL = webView.url
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        lastRequestHeaders = navigationAction.request.allHTTPHeaderFields ?? [:]
        return .allow
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse
    ) async -> WKNavigationResponsePolicy {
        if let response = navigationResponse.response as? HTTPURLResponse {
            pendingStatus = response.statusCode
            status = response.statusCode
            var headers: [String: String] = [:]
            for (key, value) in response.allHeaderFields {
                headers["\(key)"] = "\(value)"
            }
            lastResponseHeaders = headers
        }
        return .allow
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish(failure: nil)
    }

    public func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        finish(failure: .transport(error.localizedDescription))
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        finish(failure: .transport(error.localizedDescription))
    }
}
