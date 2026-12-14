import Foundation

/// A global cap on concurrent daemon work. Requests beyond the limit wait in a
/// FIFO queue; `gauge` reports the depth. One actor-isolated counter keeps the
/// policy honest without spawning a thread per request.
@MainActor
public final class RequestQueue {
    public private(set) var limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(limit: Int = 4) {
        self.limit = max(1, limit)
    }

    public var depth: Int { waiters.count }
    public var activeCount: Int { active }

    public func setLimit(_ value: Int) {
        limit = max(1, value)
        drain()
    }

    /// Take a slot, suspending until one is free. The slot is transferred
    /// directly to a waiter on release, so no wake-up is lost.
    public func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    public func release() {
        if waiters.isEmpty {
            active = max(0, active - 1)
        } else {
            let next = waiters.removeFirst()
            next.resume()
        }
    }

    private func drain() {
        while active < limit, !waiters.isEmpty {
            active += 1
            waiters.removeFirst().resume()
        }
    }
}

/// Politeness per host: spread requests at least `intervalMs` apart. A reservation
/// is taken before sleeping so parallel callers queue behind each other.
@MainActor
public final class HostRateLimiter {
    public var intervalMs: Double
    private var last: [String: Date] = [:]

    public init(intervalMs: Double = 250) {
        self.intervalMs = max(0, intervalMs)
    }

    public func wait(host: String) async {
        guard intervalMs > 0 else { return }
        let now = Date()
        let earliest = (last[host] ?? .distantPast).addingTimeInterval(intervalMs / 1000)
        let rawDelay = earliest.timeIntervalSince(now)
        // A corrupt or hand-edited config must not turn into an unbounded sleep
        // or an invalid UInt64 conversion.
        let delay = min(max(0, rawDelay), 600)
        if last[host] == nil, last.count >= 512,
           let oldest = last.min(by: { $0.value < $1.value })?.key
        {
            last.removeValue(forKey: oldest)
        }
        last[host] = now.addingTimeInterval(delay)
        if delay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    public func reset() {
        last.removeAll()
    }
}

/// Refractory's hard deny on executables and archives. `--allow-download` names
/// extensions that become permitted for a session or fetch.
public enum DownloadPolicy {
    public static let deniedExtensions: Set<String> = [
        "app", "dmg", "pkg", "mpkg", "exe", "msi", "bat", "cmd", "com", "scr",
        "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "iso", "bin", "jar",
        "sh", "ps1", "apk", "deb", "rpm", "crx", "xpi",
    ]

    public static let deniedContentTypes: Set<String> = [
        "application/zip",
        "application/x-gzip",
        "application/x-tar",
        "application/x-7z-compressed",
        "application/x-rar-compressed",
        "application/x-apple-diskimage",
        "application/x-msdownload",
        "application/x-msdos-program",
        "application/vnd.android.package-archive",
        "application/x-xpinstall",
    ]

    /// Normalize an extension or filename to a bare lowercased extension.
    public static func normalizeExtension(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let dot = text.lastIndex(of: "."), text.distance(from: dot, to: text.endIndex) > 1 {
            text = String(text[text.index(after: dot)...])
        }
        return text
    }

    public static func denied(
        url: URL,
        contentType: String?,
        allow: Set<String>
    ) -> Bool {
        let ext = url.pathExtension.lowercased()
        let type = contentType?.split(separator: ";").first.map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        } ?? ""
        let deniedByExtension = deniedExtensions.contains(ext) && !allow.contains(ext)
        let typeExtension = extensionForContentType(type)
        let allowedByType = typeExtension.map { allow.contains($0) } ?? false
        let deniedByType = deniedContentTypes.contains(type) && !allowedByType && !allow.contains(ext)
        return deniedByExtension || deniedByType
    }

    static func extensionForContentType(_ type: String) -> String? {
        switch type {
        case "application/zip": return "zip"
        case "application/x-gzip": return "gz"
        case "application/x-tar": return "tar"
        case "application/x-7z-compressed": return "7z"
        case "application/x-rar-compressed": return "rar"
        case "application/x-apple-diskimage": return "dmg"
        case "application/x-msdownload", "application/x-msdos-program": return "exe"
        case "application/vnd.android.package-archive": return "apk"
        case "application/x-xpinstall": return "xpi"
        default: return nil
        }
    }
}
