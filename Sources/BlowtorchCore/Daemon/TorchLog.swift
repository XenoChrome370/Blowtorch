import Foundation

/// Appends daemon diagnostics to `~/.blowtorch/blowtorchd.log` and keeps the
/// last few errors in memory so `bt assay` can report them without reparsing an
/// arbitrarily large file.
public final class TorchLog: @unchecked Sendable {
    private let url: URL
    private let queue = DispatchQueue(label: "app.blowtorch.log", qos: .utility)
    private let lock = NSLock()
    private var lastErrors: [String] = []
    private let isoFormatter = ISO8601DateFormatter()

    public init(url: URL) {
        self.url = url
        isoFormatter.formatOptions = [.withInternetDateTime]
        lastErrors = Self.readRecentErrors(from: url, limit: 20)
    }

    public func write(_ level: String, _ message: String) {
        let line = "\(isoFormatter.string(from: Date())) \(level) \(message)\n"
        recordError(level: level, line: line)
        queue.async { [url] in
            Self.append(line, to: url)
        }
    }

    public func info(_ message: String) { write("INFO", message) }
    public func warn(_ message: String) { write("WARN", message) }
    public func error(_ message: String) { write("ERROR", message) }

    public func recentErrors(limit: Int = 10) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(lastErrors.suffix(limit))
    }

    public func flush() {
        queue.sync {}
    }

    private func recordError(level: String, line: String) {
        guard level == "ERROR" else { return }
        lock.lock()
        lastErrors.append(line.trimmingCharacters(in: .newlines))
        if lastErrors.count > 20 { lastErrors.removeFirst(lastErrors.count - 20) }
        lock.unlock()
    }

    private static func readRecentErrors(from url: URL, limit: Int) -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let errors = text.split(separator: "\n").filter { $0.contains(" ERROR ") }
        return Array(errors.suffix(limit)).map(String.init)
    }

    private static func append(_ line: String, to url: URL) {
        let manager = FileManager.default
        try? manager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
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
            // A logging failure must never take the daemon down.
        }
    }
}
