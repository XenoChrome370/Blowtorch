import Darwin
import Foundation

/// Warms the system DNS resolver for hosts that are about to be visited.
///
/// WebKit resolves names inside its own network process, but macOS keeps one
/// shared resolver cache in `mDNSResponder`. Resolving a host here means the
/// navigation that follows starts its TCP/TLS handshake without waiting for a
/// name lookup. This resolves names only: it opens no sockets and fetches no
/// pages.
@MainActor
public final class NavigationPreheat {
    public static let shared = NavigationPreheat()

    /// Lookups run here, off the main thread, at an efficiency QoS.
    private let queue = DispatchQueue(label: "app.blowtorch.preheat", qos: .utility)
    /// Hosts looked up this session, with the time we asked. Repeats inside
    /// `ttl` are ignored.
    private var resolved: [String: Date] = [:]
    private static let ttl: TimeInterval = 5 * 60
    private static let cap = 512

    private init() {}

    /// Resolve `url`'s host. Safe to call on every request.
    public func expect(_ url: URL?, enabled: Bool = true) {
        guard enabled else { return }
        guard let host = Self.host(of: url) else { return }
        let now = Date()
        if let last = resolved[host], now.timeIntervalSince(last) < Self.ttl { return }
        if resolved.count >= Self.cap, let oldest = resolved.min(by: { $0.value < $1.value })?.key {
            resolved.removeValue(forKey: oldest)
        }
        resolved[host] = now
        queue.async { Self.resolve(host) }
    }

    /// Convenience for an absolute URL string.
    public func expect(_ raw: String, enabled: Bool = true) {
        guard !raw.isEmpty, let url = URL(string: raw) else { return }
        expect(url, enabled: enabled)
    }

    /// Forget which hosts were warmed after memory pressure.
    public func reset() {
        resolved.removeAll(keepingCapacity: false)
    }

    private static func host(of url: URL?) -> String? {
        guard let url, let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let scheme = url.scheme?.lowercased()
        guard scheme == "http" || scheme == "https" else { return nil }
        // Loopback and bare IPs skip the resolver entirely.
        if host == "localhost" || host == "::1" || host.hasPrefix("127.") { return nil }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) { return nil }
        return host
    }

    nonisolated private static func resolve(_ host: String) {
        var hints = addrinfo()
        hints.ai_flags = AI_ADDRCONFIG
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, "443", &hints, &result)
        if let result { freeaddrinfo(result) }
        _ = status
    }
}
