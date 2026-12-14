import BlowtorchProtocol
import Foundation

/// Network phase timings gathered by an out-of-band probe. Normal navigations
/// read the page's Performance Timeline instead; this probe exists for the
/// explicit `bt flame --recheck` request, where a fresh HEAD is intended.
public struct NetworkTiming: Equatable, Sendable {
    public var dnsMs: Int
    public var connectMs: Int
    public var tlsMs: Int
    public var ttfbMs: Int
    public var totalMs: Int

    public init(dnsMs: Int = 0, connectMs: Int = 0, tlsMs: Int = 0, ttfbMs: Int = 0, totalMs: Int = 0) {
        self.dnsMs = dnsMs
        self.connectMs = connectMs
        self.tlsMs = tlsMs
        self.ttfbMs = ttfbMs
        self.totalMs = totalMs
    }

    public var jsonObject: JSONObject {
        [
            "dns_ms": .int(dnsMs),
            "connect_ms": .int(connectMs),
            "tls_ms": .int(tlsMs),
            "ttfb_ms": .int(ttfbMs),
            "total_ms": .int(totalMs),
        ]
    }
}

/// The flame graph shape: every phase of a navigation in one JSON object.
public struct FlameTiming: Equatable, Sendable {
    public var dnsMs: Int
    public var connectMs: Int
    public var tlsMs: Int
    public var ttfbMs: Int
    public var domReadyMs: Int
    public var textMs: Int
    public var settledMs: Int
    /// `urlsession` when dns/connect/tls came from the probe, `webkit` otherwise.
    public var probe: String?

    public init(
        dnsMs: Int = 0,
        connectMs: Int = 0,
        tlsMs: Int = 0,
        ttfbMs: Int = 0,
        domReadyMs: Int = 0,
        textMs: Int = 0,
        settledMs: Int = 0,
        probe: String? = nil
    ) {
        self.dnsMs = dnsMs
        self.connectMs = connectMs
        self.tlsMs = tlsMs
        self.ttfbMs = ttfbMs
        self.domReadyMs = domReadyMs
        self.textMs = textMs
        self.settledMs = settledMs
        self.probe = probe
    }

    public init(navigation: NavigationTiming, network: NetworkTiming?) {
        self.init(
            dnsMs: network?.dnsMs ?? navigation.dnsMs,
            connectMs: network?.connectMs ?? navigation.connectMs,
            tlsMs: network?.tlsMs ?? navigation.tlsMs,
            ttfbMs: network?.ttfbMs ?? navigation.ttfbMs,
            domReadyMs: navigation.domReadyMs,
            textMs: navigation.textMs,
            settledMs: navigation.settledMs,
            probe: network == nil ? "webkit" : "urlsession"
        )
    }

    /// The phase vector an agent can plot directly. `unreachedAsNull` mirrors
    /// `NavigationTiming.jsonObject(unreachedAsNull:)` so `timing` and
    /// `flame.phases` describe the same unknowns the same way.
    public func phases(unreachedAsNull: Bool = false) -> [[String: JSONValue]] {
        [
            ["phase": .string("dns"), "ms": phase(dnsMs, unreachedAsNull)],
            ["phase": .string("connect"), "ms": phase(connectMs, unreachedAsNull)],
            ["phase": .string("tls"), "ms": phase(tlsMs, unreachedAsNull)],
            ["phase": .string("ttfb"), "ms": phase(ttfbMs, unreachedAsNull)],
            ["phase": .string("dom_ready"), "ms": phase(domReadyMs, unreachedAsNull)],
            ["phase": .string("text"), "ms": phase(textMs, unreachedAsNull)],
            ["phase": .string("settled"), "ms": phase(settledMs, unreachedAsNull)],
        ]
    }

    private func phase(_ milliseconds: Int, _ unreachedAsNull: Bool) -> JSONValue {
        unreachedAsNull && milliseconds == 0 ? .null : .int(milliseconds)
    }

    public func jsonObject(unreachedAsNull: Bool = false) -> JSONObject {
        [
            "dns_ms": phase(dnsMs, unreachedAsNull),
            "connect_ms": phase(connectMs, unreachedAsNull),
            "tls_ms": phase(tlsMs, unreachedAsNull),
            "ttfb_ms": phase(ttfbMs, unreachedAsNull),
            "dom_ready_ms": phase(domReadyMs, unreachedAsNull),
            "text_ms": phase(textMs, unreachedAsNull),
            "settled_ms": phase(settledMs, unreachedAsNull),
            "probe": probe.map(JSONValue.string) ?? .null,
            "phases": .array(phases(unreachedAsNull: unreachedAsNull).map(JSONValue.object)),
        ]
    }
}

/// Measures DNS/connect/TLS/TTFB with `URLSessionTaskMetrics`. A HEAD request is
/// cheap and does not read the body; failures return nil and the caller falls
/// back to WebKit's coarser numbers.
public enum TimingProbe {
    public static func measure(_ url: URL, timeout: TimeInterval = 15) async -> NetworkTiming? {
        let collector = MetricsCollector()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration, delegate: collector, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = timeout
        let task = session.dataTask(with: request)
        task.resume()
        await collector.wait()
        return collector.timing()
    }
}

private final class MetricsCollector: NSObject, URLSessionTaskDelegate {
    private let lock = NSLock()
    private var metrics: URLSessionTaskMetrics?
    private var continuation: CheckedContinuation<Void, Never>?
    private var finished = false

    func finish() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if finished {
                lock.unlock()
                continuation.resume()
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func timing() -> NetworkTiming? {
        lock.lock()
        let metrics = self.metrics
        lock.unlock()
        guard let transaction = metrics?.transactionMetrics.last else { return nil }
        return NetworkTiming(
            dnsMs: ms(transaction.domainLookupStartDate, transaction.domainLookupEndDate),
            connectMs: ms(transaction.connectStartDate, transaction.connectEndDate),
            tlsMs: ms(transaction.secureConnectionStartDate, transaction.secureConnectionEndDate),
            ttfbMs: ms(transaction.requestStartDate, transaction.responseStartDate),
            totalMs: ms(transaction.fetchStartDate, transaction.responseEndDate)
        )
    }

    private func ms(_ start: Date?, _ end: Date?) -> Int {
        guard let start, let end else { return 0 }
        return Int(max(0, end.timeIntervalSince(start)) * 1000)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        lock.lock()
        self.metrics = metrics
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish()
    }
}
