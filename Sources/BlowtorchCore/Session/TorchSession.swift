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
        lastActionAt = Date()
        currentURL = url
        title = ""
        status = nil
        pendingStatus = nil
        lastFailure = nil
        didFinishLoading = false
        navigationStartedAt = Date()
        NavigationPreheat.shared.expect(url, enabled: preheat)

        if let timeoutTask { timeoutTask.cancel() }
        timeoutTask = Task { [weak self] in
            let nanoseconds = UInt64(max(timeout, 0.1) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.finish(failure: .timeout)
            }
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.continuation = continuation
            webView.load(URLRequest(url: url))
        }

        if title.isEmpty, lastFailure == nil {
            if let value = try? await webView.evaluateJavaScript("document.title"),
               let string = value as? String
            {
                title = string.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if title.isEmpty, let host = (webView.url ?? url).host {
            title = host
        }

        lastTiming = NavigationTiming(
            dnsMs: 0,
            connectMs: 0,
            tlsMs: 0,
            ttfbMs: lastTiming?.ttfbMs ?? 0,
            textMs: lastTiming?.textMs ?? 0
        )
        let finalURL = (webView.url ?? currentURL ?? url).absoluteString
        return IgniteOutcome(
            sessionID: id,
            url: finalURL,
            title: title,
            status: status,
            timing: lastTiming ?? NavigationTiming(),
            failure: lastFailure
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
