import Darwin
import Foundation

/// Warms the system DNS resolver for hosts the user is about to visit.
///
/// WebKit resolves names inside its own network process, but macOS keeps one
/// shared resolver cache in `mDNSResponder`. Resolving a host here means the
/// navigation that follows starts its TCP/TLS handshake without waiting for a
/// name lookup. This resolves names only: it opens no sockets and fetches no
/// pages, so nothing is downloaded ahead of the user.
@MainActor
final class NavigationPreheat {
    static let shared = NavigationPreheat()

    /// Lookups run here, off the main thread, at an efficiency QoS.
    private let queue = DispatchQueue(label: "app.blowtorch.preheat", qos: .utility)
    /// Hosts looked up this session, with the time we asked. Typing and link
    /// hovering fire often; repeats inside `ttl` are ignored.
    private var resolved: [String: Date] = [:]
    private static let ttl: TimeInterval = 5 * 60
    private static let cap = 512

    private init() {}

    /// Resolve `url`'s host. Safe to call on every keystroke or hover.
    func expect(_ url: URL?) {
        guard BrowserPreferences.shared.preheatNetwork else { return }
        guard let host = Self.host(of: url) else { return }
        let now = Date()
        if let last = resolved[host], now.timeIntervalSince(last) < Self.ttl { return }
        if resolved.count >= Self.cap, let oldest = resolved.min(by: { $0.value < $1.value })?.key {
            resolved.removeValue(forKey: oldest)
        }
        resolved[host] = now
        queue.async { Self.resolve(host) }
    }

    /// Forget which hosts were warmed, so a long session does not keep the map
    /// after the system has been under pressure. Later hovers resolve again.
    func reset() {
        resolved.removeAll(keepingCapacity: false)
    }

    /// Convenience for an absolute URL string, such as a hovered link.
    func expect(_ raw: String) {
        guard !raw.isEmpty, let url = URL(string: raw) else { return }
        expect(url)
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
