import BlowtorchProtocol
import Foundation

/// Form state captured for a quench. Controls are addressed by document order,
/// which is stable after the DOM is restored from the same HTML.
public struct QuenchControl: Codable, Equatable, Sendable {
    public var type: String
    public var value: String
    public var checked: Bool

    public init(type: String, value: String, checked: Bool) {
        self.type = type
        self.value = value
        self.checked = checked
    }
}

/// A frozen session: the DOM, form state, scroll offset, and the history the
/// session had reached. Blue-flame sessions are never frozen.
public struct QuenchSnapshot: Codable, Equatable, Sendable {
    public static let format = "blowtorch-quench"
    public static let currentVersion = 1

    public var format: String
    public var version: Int
    public var name: String
    public var session: String
    public var url: String
    public var title: String
    public var html: String
    public var controls: [QuenchControl]
    public var scrollX: Double
    public var scrollY: Double
    public var history: [String]
    public var historyIndex: Int
    public var nozzle: String
    public var blue: Bool
    public var createdAt: Date

    public init(
        name: String,
        session: String,
        url: String,
        title: String,
        html: String,
        controls: [QuenchControl] = [],
        scrollX: Double = 0,
        scrollY: Double = 0,
        history: [String] = [],
        historyIndex: Int = 0,
        nozzle: String = "default",
        blue: Bool = false,
        createdAt: Date = Date()
    ) {
        self.format = QuenchSnapshot.format
        self.version = QuenchSnapshot.currentVersion
        self.name = name
        self.session = session
        self.url = url
        self.title = title
        self.html = html
        self.controls = controls
        self.scrollX = scrollX
        self.scrollY = scrollY
        self.history = history
        self.historyIndex = historyIndex
        self.nozzle = nozzle
        self.blue = blue
        self.createdAt = createdAt
    }

    public var bytes: Int { html.utf8.count }
}

public struct QuenchSummary: Equatable, Sendable {
    public var name: String
    public var session: String
    public var url: String
    public var title: String
    public var nozzle: String
    public var blue: Bool
    public var createdAt: Date
    public var bytes: Int
    public var history: Int
    public var historyIndex: Int

    public var ageSeconds: Double { max(0, Date().timeIntervalSince(createdAt)) }

    public var jsonObject: JSONObject {
        [
            "name": .string(name),
            "session": .string(session),
            "url": .string(url),
            "title": .string(title),
            "nozzle": .string(nozzle),
            "blue": .bool(blue),
            "created_at": .double(createdAt.timeIntervalSince1970),
            "age_seconds": .double(ageSeconds),
            "bytes": .int(bytes),
            "history": .int(history),
            "history_index": .int(historyIndex),
        ]
    }
}

/// Persists quenched sessions as one JSON file each under `~/.blowtorch/quenched`.
public final class QuenchStore {
    public let directory: URL

    private let manager = FileManager.default
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }()
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    public init(directory: URL) {
        self.directory = directory
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    public static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 64 else { return false }
        guard name.first != ".", !name.contains("/"), !name.contains("\\") else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        return name.unicodeScalars.allSatisfy(allowed.contains)
    }

    public func fileURL(name: String) -> URL {
        directory.appendingPathComponent("\(name).json")
    }

    public func exists(_ name: String) -> Bool {
        manager.fileExists(atPath: fileURL(name: name).path)
    }

    @discardableResult
    public func save(_ snapshot: QuenchSnapshot) throws -> URL {
        guard Self.isValidName(snapshot.name) else {
            throw QuenchError.invalidName(snapshot.name)
        }
        let data = try encoder.encode(snapshot)
        let url = fileURL(name: snapshot.name)
        try data.write(to: url, options: .atomic)
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }

    public func load(_ name: String) -> QuenchSnapshot? {
        guard Self.isValidName(name), let data = try? Data(contentsOf: fileURL(name: name)) else {
            return nil
        }
        return try? decoder.decode(QuenchSnapshot.self, from: data)
    }

    public func list() -> [QuenchSummary] {
        guard let contents = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return contents.compactMap { url -> QuenchSummary? in
            guard url.pathExtension.lowercased() == "json",
                  let data = try? Data(contentsOf: url),
                  let snapshot = try? decoder.decode(QuenchSnapshot.self, from: data)
            else { return nil }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? snapshot.bytes
            return QuenchSummary(
                name: snapshot.name,
                session: snapshot.session,
                url: snapshot.url,
                title: snapshot.title,
                nozzle: snapshot.nozzle,
                blue: snapshot.blue,
                createdAt: snapshot.createdAt,
                bytes: size,
                history: snapshot.history.count,
                historyIndex: snapshot.historyIndex
            )
        }
        .sorted { $0.createdAt > $1.createdAt }
    }

    @discardableResult
    public func drop(_ name: String) -> Bool {
        guard Self.isValidName(name) else { return false }
        let url = fileURL(name: name)
        guard manager.fileExists(atPath: url.path) else { return false }
        try? manager.removeItem(at: url)
        return true
    }
}

public enum QuenchError: Error, Equatable, Sendable {
    case invalidName(String)
}

extension QuenchError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidName(let name):
            return "invalid quench name '\(name)'; use letters, digits, '.', '_' or '-'"
        }
    }
}
