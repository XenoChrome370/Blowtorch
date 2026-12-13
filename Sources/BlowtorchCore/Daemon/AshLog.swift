import BlowtorchProtocol
import Foundation

/// The audit trail the burn leaves behind. Phase 3 writes one line per spark;
/// Phase 5 extends the same file with navigation, request, and diff events.
///
/// A single JSON object per line, sorted keys, appended off the main thread so a
/// slow disk never stalls a page.
public final class AshLog: @unchecked Sendable {
    public let url: URL

    private let queue = DispatchQueue(label: "app.blowtorch.ash", qos: .utility)
    private let lock = NSLock()
    private var lineCount: Int = 0
    private let isoFormatter = ISO8601DateFormatter()

    public init(url: URL) {
        self.url = url
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
    }

    /// Appends one event. `ts` (ISO-8601) and `event` are added if missing.
    public func append(_ fields: JSONObject) {
        var event = fields
        if event["ts"] == nil { event["ts"] = .string(isoFormatter.string(from: Date())) }
        guard let line = try? NDJSON.encodeLineString(event) else { return }
        lock.lock()
        lineCount += 1
        lock.unlock()
        queue.async { [url] in
            Self.append(line, to: url)
        }
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return lineCount
    }

    public func flush() {
        queue.sync {}
    }

    private static func append(_ line: String, to url: URL) {
        let manager = FileManager.default
        if !manager.fileExists(atPath: url.path) {
            manager.createFile(
                atPath: url.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            )
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            if let data = line.data(using: .utf8) {
                try handle.write(contentsOf: data)
            }
        } catch {
            // An audit write must never take the daemon down.
        }
    }
}
