import BlowtorchProtocol
import Foundation

/// Reads `config.json` once, then reloads when the file's mtime changes. Writes
/// are atomic and 0600.
public final class ConfigStore {
    public let paths: BlowtorchPaths
    public private(set) var config: TorchConfig
    public private(set) var lastLoadError: String?

    private let log: TorchLog
    private var lastModified: Date?

    public init(paths: BlowtorchPaths, log: TorchLog) {
        self.paths = paths
        self.log = log
        self.config = TorchConfig()
        load(createIfMissing: true)
    }

    public var path: String { paths.config.path }

    public var hasLoadError: Bool { lastLoadError != nil }

    public func reloadIfChanged() {
        let modified = modificationDate()
        guard modified != lastModified else { return }
        load(createIfMissing: false)
    }

    public func reload() {
        load(createIfMissing: false)
    }

    public func set(_ value: JSONValue, for key: String) throws -> JSONValue {
        var next = config
        try next.set(value, for: key)
        try write(next)
        config = next
        return try next.value(for: key)
    }

    public func reset() throws {
        try write(TorchConfig())
        config = TorchConfig()
        lastLoadError = nil
    }

    public func write(_ next: TorchConfig) throws {
        try paths.createDirectories()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(next)
        data.append(0x0A)
        try data.write(to: paths.config, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: paths.config.path
        )
        lastModified = modificationDate()
        lastLoadError = nil
    }

    private func load(createIfMissing: Bool) {
        let manager = FileManager.default
        guard manager.fileExists(atPath: paths.config.path) else {
            lastModified = nil
            if createIfMissing {
                do {
                    try write(TorchConfig())
                    log.info("wrote default config at \(paths.config.path)")
                } catch {
                    lastLoadError = error.localizedDescription
                    log.error("could not write default config: \(error.localizedDescription)")
                }
            }
            return
        }
        do {
            let data = try Data(contentsOf: paths.config)
            config = try JSONDecoder().decode(TorchConfig.self, from: data)
            lastLoadError = nil
        } catch {
            // Keep the last good config. A malformed edit should not brick a
            // running fleet; assay reports the parse error.
            lastLoadError = error.localizedDescription
            log.error("could not read config: \(error.localizedDescription)")
        }
        lastModified = modificationDate()
    }

    private func modificationDate() -> Date? {
        try? FileManager.default.attributesOfItem(atPath: paths.config.path)[.modificationDate] as? Date
    }
}
