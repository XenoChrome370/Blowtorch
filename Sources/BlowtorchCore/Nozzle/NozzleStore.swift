import BlowtorchProtocol
import Foundation

/// The identity a session burns through: a cookie jar, storage, user-agent,
/// proxy, and an optional header set. A nozzle is a directory on disk holding
/// one `nozzle.json`, so it can be copied, archived, or thrown away.
public struct NozzleIdentity: Codable, Equatable, Sendable {
    public static let syntheticNames: Set<String> = ["default", "none"]

    public var name: String
    public var createdAt: Date
    public var updatedAt: Date
    public var userAgent: String?
    public var proxy: String?
    public var headers: [String: String]
    public var blue: Bool
    /// The UUID WebKit keys this nozzle's persistent data store by.
    public var identifier: String

    public init(
        name: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        userAgent: String? = nil,
        proxy: String? = nil,
        headers: [String: String] = [:],
        blue: Bool = false,
        identifier: String = UUID().uuidString
    ) {
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.userAgent = userAgent
        self.proxy = proxy
        self.headers = headers
        self.blue = blue
        self.identifier = identifier
    }

    public var isSynthetic: Bool { Self.syntheticNames.contains(name) }

    public var jsonObject: JSONObject {
        [
            "name": .string(name),
            "created_at": .double(createdAt.timeIntervalSince1970),
            "updated_at": .double(updatedAt.timeIntervalSince1970),
            "user_agent": userAgent.map(JSONValue.string) ?? .null,
            "proxy": proxy.map(JSONValue.string) ?? .null,
            "headers": .object(headers.mapValues(JSONValue.string)),
            "blue": .bool(blue),
            "identifier": .string(identifier),
            "path": .null,
        ]
    }
}

public enum NozzleError: Error, Equatable, Sendable {
    case invalidName(String)
    case notFound(String)
    case exists(String)
    case protectedName(String)
}

extension NozzleError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidName(let name):
            return "invalid nozzle name '\(name)'; use letters, digits, '.', '_' or '-'"
        case .notFound(let name):
            return "no nozzle '\(name)'"
        case .exists(let name):
            return "nozzle '\(name)' already exists"
        case .protectedName(let name):
            return "nozzle '\(name)' is reserved"
        }
    }
}

/// Reads and writes nozzle identities under `~/.blowtorch/nozzles/<name>/`.
public final class NozzleStore {
    public let paths: BlowtorchPaths

    private let manager = FileManager.default
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }()
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    public init(paths: BlowtorchPaths) {
        self.paths = paths
        try? paths.createDirectories()
    }

    // MARK: - Names

    public static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 64 else { return false }
        guard name.first != ".", !name.contains("/"), !name.contains("\\") else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        return name.unicodeScalars.allSatisfy(allowed.contains)
    }

    // MARK: - Lookup

    public func fileURL(name: String) -> URL {
        paths.nozzleDirectory(name).appendingPathComponent("nozzle.json")
    }

    public func exists(_ name: String) -> Bool {
        guard Self.isValidName(name), !NozzleIdentity.syntheticNames.contains(name) else { return false }
        return manager.fileExists(atPath: fileURL(name: name).path)
    }

    public func load(_ name: String) -> NozzleIdentity? {
        guard Self.isValidName(name), !NozzleIdentity.syntheticNames.contains(name) else { return nil }
        guard let data = try? Data(contentsOf: fileURL(name: name)) else { return nil }
        return try? decoder.decode(NozzleIdentity.self, from: data)
    }

    /// The default and `none` nozzles are synthetic: default uses WebKit's
    /// standard store, `none` is fresh every time. Everything else is a real
    /// directory, created on first use.
    public func resolve(_ name: String) throws -> NozzleIdentity? {
        if NozzleIdentity.syntheticNames.contains(name) { return nil }
        if let existing = load(name) { return existing }
        return try create(name: name)
    }

    public func list() -> [NozzleIdentity] {
        guard let contents = try? manager.contentsOfDirectory(
            at: paths.nozzlesDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let identities = contents.compactMap { url -> NozzleIdentity? in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                return nil
            }
            let file = url.appendingPathComponent("nozzle.json")
            guard let data = try? Data(contentsOf: file) else { return nil }
            return try? decoder.decode(NozzleIdentity.self, from: data)
        }
        return identities.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: - Mutation

    @discardableResult
    public func create(
        name: String,
        blue: Bool = false,
        userAgent: String? = nil,
        proxy: String? = nil,
        headers: [String: String] = [:]
    ) throws -> NozzleIdentity {
        try validate(name)
        if exists(name) { throw NozzleError.exists(name) }
        let identity = NozzleIdentity(
            name: name,
            userAgent: userAgent,
            proxy: proxy,
            headers: headers,
            blue: blue
        )
        try save(identity)
        return identity
    }

    public func save(_ identity: NozzleIdentity) throws {
        try validate(identity.name)
        let directory = paths.nozzleDirectory(identity.name)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var next = identity
        // A corrupt or hand-edited identifier must not silently fall back to
        // WebKit's default store, which would merge this nozzle's data with the
        // default identity. Give the nozzle a fresh persistent store instead.
        if UUID(uuidString: next.identifier) == nil {
            next.identifier = UUID().uuidString
        }
        next.updatedAt = Date()
        let data = try encoder.encode(next)
        let file = directory.appendingPathComponent("nozzle.json")
        try data.write(to: file, options: .atomic)
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    @discardableResult
    public func remove(_ name: String) -> Bool {
        guard Self.isValidName(name), !NozzleIdentity.syntheticNames.contains(name) else { return false }
        let directory = paths.nozzleDirectory(name)
        guard manager.fileExists(atPath: directory.path) else { return false }
        try? manager.removeItem(at: directory)
        return true
    }

    private func validate(_ name: String) throws {
        if NozzleIdentity.syntheticNames.contains(name) { throw NozzleError.protectedName(name) }
        guard Self.isValidName(name) else { throw NozzleError.invalidName(name) }
    }
}
