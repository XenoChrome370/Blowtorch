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

    public init(dnsMs: Int = 0, connectMs: Int = 0, tlsMs: Int = 0, ttfbMs: Int = 0, textMs: Int = 0) {
        self.dnsMs = dnsMs
        self.connectMs = connectMs
        self.tlsMs = tlsMs
        self.ttfbMs = ttfbMs
        self.textMs = textMs
    }

    public var jsonObject: JSONObject {
        [
            "dns_ms": .int(dnsMs),
            "connect_ms": .int(connectMs),
            "tls_ms": .int(tlsMs),
            "ttfb_ms": .int(ttfbMs),
            "text_ms": .int(textMs),
        ]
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

/// One off-screen page. The `WKWebView` lives in a borderless window that is
/// never ordered on screen, so WebKit still gets the host it expects while
/// nothing is composited to a display.
@MainActor
public final class TorchSession: NSObject {
    public let id: String
    public let webView: WKWebView
    public let privateBrowsing: Bool
    public let createdAt: Date

    public private(set) var lastActionAt: Date
    public private(set) var title: String = ""
    public private(set) var currentURL: URL?
    public private(set) var status: Int?
    public private(set) var lastTiming: NavigationTiming?
    public private(set) var lastFailure: PageFailure?

    private let window: NSWindow
    private var continuation: CheckedContinuation<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var didFinishLoading = false
    private var pendingStatus: Int?
    private var navigationStartedAt = Date()
    private var pendingUploadFiles: [URL]?

    public init(
        id: String,
        url: URL,
        privateBrowsing: Bool,
        blockAds: Bool,
        contentRules: ContentRuleStore
    ) {
        self.id = id
        self.privateBrowsing = privateBrowsing
        self.createdAt = Date()
        self.lastActionAt = Date()
        self.currentURL = url

        let configuration = PageConfiguration.makeConfiguration(privateBrowsing: privateBrowsing)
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

        public var jsonObject: JSONObject {
            [
                "result": .string(result),
                "url": .string(url),
                "title": .string(title),
                "navigated": .bool(navigated),
            ]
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
        guard let (nodes, html) = await BeamExtractor.walk(webView) else { return .empty }
        let document = BeamDocument.assemble(nodes, html: html)
        let map = Dictionary(uniqueKeysWithValues: document.blocks.map { ($0.key, $0.id) })
        _ = try? await webView.evaluateJavaScript(PageScript.stamp(map))
        return document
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

    // MARK: - Navigation helpers

    private func beginNavigation(timeout: TimeInterval) {
        lastActionAt = Date()
        lastFailure = nil
        didFinishLoading = false
        pendingStatus = nil
        navigationStartedAt = Date()

        if let timeoutTask { timeoutTask.cancel() }
        timeoutTask = Task { [weak self] in
            let nanoseconds = UInt64(max(timeout, 0.1) * 1_000_000_000)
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
        lastTiming = NavigationTiming(
            dnsMs: 0,
            connectMs: 0,
            tlsMs: 0,
            ttfbMs: lastTiming?.ttfbMs ?? 0,
            textMs: lastTiming?.textMs ?? 0
        )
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
        return PageActionResult(
            result: result,
            url: after?.absoluteString ?? "",
            title: webView.title ?? title,
            navigated: before != after
        )
    }

    public func teardown() {
        timeoutTask?.cancel()
        timeoutTask = nil
        if let continuation {
            self.continuation = nil
            continuation.resume()
        }
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.removeFromSuperview()
        window.contentView = nil
        window.orderOut(nil)
        window.close()
    }

    public var summary: JSONObject {
        let rss = SystemMetrics.residentBytes()
        return [
            "id": .string(id),
            "url": .string((webView.url ?? currentURL)?.absoluteString ?? ""),
            "title": .string(title),
            "age_seconds": .double(max(0, Date().timeIntervalSince(createdAt))),
            "last_action_seconds_ago": .double(max(0, Date().timeIntervalSince(lastActionAt))),
            "rss_bytes": .int(rss),
            "private": .bool(privateBrowsing),
            "status": status.map(JSONValue.int) ?? .null,
        ]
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
        timing.textMs = elapsed
        if timing.ttfbMs == 0 { timing.ttfbMs = elapsed }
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
        timing.ttfbMs = elapsed
        lastTiming = timing
        currentURL = webView.url
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse
    ) async -> WKNavigationResponsePolicy {
        if let response = navigationResponse.response as? HTTPURLResponse {
            pendingStatus = response.statusCode
            status = response.statusCode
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
