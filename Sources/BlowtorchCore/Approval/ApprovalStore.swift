import BlowtorchProtocol
import CryptoKit
import Foundation

public enum ApprovalStatus: String, Codable, Equatable, Sendable {
    case pending
    case approved
    case rejected
    case consumed
}

/// One human approval request, bound to the exact session, action, and target.
/// Files live under `~/.blowtorch/approvals/` with mode 0600.
public struct ApprovalRecord: Codable, Equatable, Sendable {
    public var id: String
    public var session: String
    public var action: String
    /// Human-readable description of the intended target.
    public var target: String
    /// A digest of the action plus target identity. Approval is refused if the
    /// page resolves to a different target.
    public var targetHash: String
    public var reason: String?
    public var createdAt: Date
    public var expiresAt: Date
    public var status: ApprovalStatus
    public var decidedAt: Date?
    public var consumedAt: Date?
    public var note: String?

    public init(
        id: String,
        session: String,
        action: String,
        target: String,
        targetHash: String,
        reason: String? = nil,
        createdAt: Date = Date(),
        expiresAt: Date,
        status: ApprovalStatus = .pending,
        decidedAt: Date? = nil,
        consumedAt: Date? = nil,
        note: String? = nil
    ) {
        self.id = id
        self.session = session
        self.action = action
        self.target = target
        self.targetHash = targetHash
        self.reason = reason
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.status = status
        self.decidedAt = decidedAt
        self.consumedAt = consumedAt
        self.note = note
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        status == .pending || status == .approved ? now >= expiresAt : false
    }

    public var jsonObject: JSONObject {
        [
            "id": .string(id),
            "session": .string(session),
            "action": .string(action),
            "target": .string(target),
            "target_hash": .string(targetHash),
            "reason": reason.map(JSONValue.string) ?? .null,
            "created_at": .double(createdAt.timeIntervalSince1970),
            "expires_at": .double(expiresAt.timeIntervalSince1970),
            "expires_in_seconds": .double(max(0, expiresAt.timeIntervalSinceNow)),
            "status": .string(status.rawValue),
            "expired": .bool(isExpired()),
            "decided_at": decidedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
            "consumed_at": consumedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
            "note": note.map(JSONValue.string) ?? .null,
        ]
    }
}

public enum ApprovalError: Error, Equatable, Sendable {
    case notFound(String)
    case expired(String)
    case wrongStatus(String, ApprovalStatus)
    case mismatch(String)
    case invalidID(String)
}

extension ApprovalError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound(let id): return "no approval '\(id)'"
        case .expired(let id): return "approval '\(id)' has expired"
        case .wrongStatus(let id, let status): return "approval '\(id)' is \(status.rawValue)"
        case .mismatch(let id): return "approval '\(id)' does not match this session, action, or target"
        case .invalidID(let id): return "invalid approval id '\(id)'"
        }
    }
}

public final class ApprovalStore {
    public let directory: URL
    public var ttlSeconds: Double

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

    public init(directory: URL, ttlSeconds: Double = 120) {
        self.directory = directory
        self.ttlSeconds = max(1, ttlSeconds)
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    public static func isValidID(_ id: String) -> Bool {
        id.count == 16 && id.allSatisfy { $0.isHexDigit }
    }

    /// A stable digest of the action and target identity. The daemon never
    /// trusts the human-readable target alone.
    public static func targetHash(action: String, target: String) -> String {
        SHA256.hash(data: Data("\(action)\u{1f}\(target)".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    @discardableResult
    public func create(
        session: String,
        action: String,
        target: String,
        targetHash: String? = nil,
        reason: String? = nil,
        ttlSeconds: Double? = nil,
        now: Date = Date()
    ) throws -> ApprovalRecord {
        let id = Self.newID()
        let ttl = max(1, ttlSeconds ?? self.ttlSeconds)
        let record = ApprovalRecord(
            id: id,
            session: session,
            action: action,
            target: target,
            targetHash: targetHash ?? Self.targetHash(action: action, target: target),
            reason: reason,
            createdAt: now,
            expiresAt: now.addingTimeInterval(ttl)
        )
        try save(record)
        prune(now: now)
        return record
    }

    public func load(_ id: String) throws -> ApprovalRecord {
        guard Self.isValidID(id) else { throw ApprovalError.invalidID(id) }
        guard let data = try? Data(contentsOf: fileURL(id)),
              let record = try? decoder.decode(ApprovalRecord.self, from: data)
        else { throw ApprovalError.notFound(id) }
        return record
    }

    public func list(includeExpired: Bool = true, now: Date = Date()) -> [ApprovalRecord] {
        let records = files().compactMap { file -> ApprovalRecord? in
            guard let data = try? Data(contentsOf: file),
                  let record = try? decoder.decode(ApprovalRecord.self, from: data)
            else { return nil }
            return record
        }
        .filter { includeExpired || !$0.isExpired(at: now) }
        return records.sorted { $0.createdAt > $1.createdAt }
    }

    @discardableResult
    public func decide(
        _ id: String,
        approved: Bool,
        note: String? = nil,
        now: Date = Date()
    ) throws -> ApprovalRecord {
        var record = try load(id)
        if record.isExpired(at: now) {
            throw ApprovalError.expired(id)
        }
        guard record.status == .pending else {
            throw ApprovalError.wrongStatus(id, record.status)
        }
        record.status = approved ? .approved : .rejected
        record.decidedAt = now
        record.note = note
        try save(record)
        return record
    }

    /// Atomically consume a matching approval. A consumed or mismatched record
    /// can never be used again, which is what prevents replay.
    @discardableResult
    public func consume(
        _ id: String,
        session: String,
        action: String,
        targetHash: String,
        now: Date = Date()
    ) throws -> ApprovalRecord {
        var record = try load(id)
        if record.status == .consumed || record.status == .rejected {
            throw ApprovalError.wrongStatus(id, record.status)
        }
        if record.isExpired(at: now) {
            throw ApprovalError.expired(id)
        }
        guard record.status == .approved else {
            throw ApprovalError.wrongStatus(id, record.status)
        }
        guard record.session == session,
              record.action == action,
              record.targetHash == targetHash
        else {
            throw ApprovalError.mismatch(id)
        }
        record.status = .consumed
        record.consumedAt = now
        try save(record)
        return record
    }

    @discardableResult
    public func reject(_ id: String, note: String? = nil, now: Date = Date()) throws -> ApprovalRecord {
        try decide(id, approved: false, note: note, now: now)
    }

    @discardableResult
    public func drop(_ id: String) -> Bool {
        guard Self.isValidID(id) else { return false }
        let file = fileURL(id)
        guard manager.fileExists(atPath: file.path) else { return false }
        try? manager.removeItem(at: file)
        return true
    }

    // MARK: - Storage

    private func save(_ record: ApprovalRecord) throws {
        let data = try encoder.encode(record)
        try data.write(to: fileURL(record.id), options: .atomic)
        try? manager.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL(record.id).path
        )
    }

    private func fileURL(_ id: String) -> URL {
        directory.appendingPathComponent(id + ".json")
    }

    private func files() -> [URL] {
        guard let contents = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return contents.filter { $0.pathExtension.lowercased() == "json" }
    }

    private static func newID() -> String {
        let value = UInt64.random(in: 0...UInt64.max)
        return String(format: "%016llx", value)
    }

    /// Consumed and rejected records are retained briefly for auditability but
    /// bounded. Pending records that expired more than a day ago are dropped.
    private func prune(now: Date = Date()) {
        var all = files()
        let cap = 500
        if all.count > cap {
            let extras = all.count - cap
            all.sort { lhs, rhs in
                let left = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let right = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return left < right
            }
            for url in all.prefix(extras) { try? manager.removeItem(at: url) }
        }
        for url in all {
            guard let data = try? Data(contentsOf: url),
                  let record = try? decoder.decode(ApprovalRecord.self, from: data)
            else { continue }
            let terminal = record.status == .consumed || record.status == .rejected
            if terminal, let decided = record.decidedAt ?? record.consumedAt,
               now.timeIntervalSince(decided) > 7 * 24 * 60 * 60 {
                try? manager.removeItem(at: url)
            } else if record.status == .pending, record.isExpired(at: now),
                      now.timeIntervalSince(record.expiresAt) > 24 * 60 * 60 {
                try? manager.removeItem(at: url)
            }
        }
    }
}
