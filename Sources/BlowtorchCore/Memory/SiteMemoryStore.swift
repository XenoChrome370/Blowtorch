import BlowtorchProtocol
import CryptoKit
import Foundation

public enum MemoryKind: String, Codable, Equatable, Sendable {
    case link
    case button
    case field
    case form
}

/// A remembered, non-secret site landmark. Values, cookies, and credentials are
/// never stored; only a role, accessible name, and a sanitized URL shape.
public struct MemoryEntry: Codable, Equatable, Sendable {
    public var key: String
    public var kind: MemoryKind
    public var role: String
    public var name: String
    public var href: String?
    public var inputType: String?
    public var required: Bool?
    public var sensitive: Bool?
    public var form: String?
    public var hits: Int
    public var createdAt: Date
    public var lastSeen: Date

    public init(
        key: String,
        kind: MemoryKind,
        role: String,
        name: String,
        href: String? = nil,
        inputType: String? = nil,
        required: Bool? = nil,
        sensitive: Bool? = nil,
        form: String? = nil,
        hits: Int = 1,
        createdAt: Date = Date(),
        lastSeen: Date = Date()
    ) {
        self.key = key
        self.kind = kind
        self.role = role
        self.name = name
        self.href = href
        self.inputType = inputType
        self.required = required
        self.sensitive = sensitive
        self.form = form
        self.hits = hits
        self.createdAt = createdAt
        self.lastSeen = lastSeen
    }

    public var jsonObject: JSONObject {
        var object: JSONObject = [
            "key": .string(key),
            "kind": .string(kind.rawValue),
            "role": .string(role),
            "name": .string(name),
            "hits": .int(hits),
            "created_at": .double(createdAt.timeIntervalSince1970),
            "last_seen": .double(lastSeen.timeIntervalSince1970),
            "age_seconds": .double(max(0, Date().timeIntervalSince(lastSeen))),
        ]
        if let href, !href.isEmpty { object["href"] = .string(href) }
        if let inputType, !inputType.isEmpty { object["input_type"] = .string(inputType) }
        if let required { object["required"] = .bool(required) }
        if let sensitive, sensitive { object["sensitive"] = .bool(true) }
        if let form, !form.isEmpty { object["form"] = .string(form) }
        return object
    }
}

public struct SiteMemoryDomain: Codable, Equatable, Sendable {
    public var version: Int
    public var host: String
    public var updatedAt: Date
    public var entries: [MemoryEntry]

    public init(
        version: Int = 1,
        host: String,
        updatedAt: Date = Date(),
        entries: [MemoryEntry] = []
    ) {
        self.version = version
        self.host = host
        self.updatedAt = updatedAt
        self.entries = entries
    }

    public var jsonObject: JSONObject {
        [
            "version": .int(version),
            "host": .string(host),
            "updated_at": .double(updatedAt.timeIntervalSince1970),
            "entries": .array(entries.map { .object($0.jsonObject) }),
            "count": .int(entries.count),
        ]
    }
}

/// Local-only, bounded website knowledge. One JSON file per host keyed by a
/// digest of the hostname, so a host can never choose its own path.
public final class SiteMemoryStore {
    public let directory: URL
    public var maxEntriesPerDomain: Int
    public var maxBytes: Int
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

    public init(
        directory: URL,
        maxEntriesPerDomain: Int = 256,
        maxBytes: Int = 4 * 1024 * 1024,
        ttlSeconds: Double = 30 * 24 * 60 * 60
    ) {
        self.directory = directory
        self.maxEntriesPerDomain = max(1, maxEntriesPerDomain)
        self.maxBytes = max(1024, maxBytes)
        self.ttlSeconds = max(1, ttlSeconds)
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    // MARK: - Lookup

    public func load(host: String, now: Date = Date()) -> SiteMemoryDomain? {
        guard let file = fileURL(host: host),
              let data = try? Data(contentsOf: file),
              let domain = try? decoder.decode(SiteMemoryDomain.self, from: data)
        else { return nil }
        let fresh = domain.entries.filter { now.timeIntervalSince($0.lastSeen) <= ttlSeconds }
        guard !fresh.isEmpty else { return nil }
        var copy = domain
        copy.entries = fresh
        return copy
    }

    public func list(now: Date = Date()) -> [SiteMemoryDomain] {
        files().compactMap { file in
            guard let data = try? Data(contentsOf: file),
                  let domain = try? decoder.decode(SiteMemoryDomain.self, from: data)
            else { return nil }
            let fresh = domain.entries.filter { now.timeIntervalSince($0.lastSeen) <= ttlSeconds }
            guard !fresh.isEmpty else { return nil }
            var copy = domain
            copy.entries = fresh
            return copy
        }
        .sorted { $0.host.localizedStandardCompare($1.host) == .orderedAscending }
    }

    /// Remember the non-secret structure of a page. Returns the number of new
    /// entries; repeated landmarks increment their hit count instead.
    @discardableResult
    public func learn(
        host: String,
        blocks: [BeamBlock],
        forms: [RawForm],
        now: Date = Date()
    ) -> Int {
        guard !host.isEmpty else { return 0 }
        var domain = loadRaw(host: host) ?? SiteMemoryDomain(host: host, updatedAt: now)
        let cutoff = now.addingTimeInterval(-ttlSeconds)
        domain.entries.removeAll { $0.lastSeen < cutoff }
        var index = Dictionary(uniqueKeysWithValues: domain.entries.map { ($0.key, $0) })
        var added = 0

        for block in blocks {
            guard let entry = memoryEntry(for: block, now: now) else { continue }
            if var existing = index[entry.key] {
                existing.hits += 1
                existing.lastSeen = now
                index[entry.key] = existing
            } else {
                index[entry.key] = entry
                added += 1
            }
        }
        for form in forms {
            let name = form.name ?? form.id ?? ""
            guard !name.isEmpty else { continue }
            let entry = MemoryEntry(
                key: key(kind: .form, role: "form", name: name, href: nil, form: form.key),
                kind: .form,
                role: "form",
                name: name,
                form: form.key,
                createdAt: now,
                lastSeen: now
            )
            if var existing = index[entry.key] {
                existing.hits += 1
                existing.lastSeen = now
                index[entry.key] = existing
            } else {
                index[entry.key] = entry
                added += 1
            }
        }

        var entries = Array(index.values)
        entries.sort { lhs, rhs in
            if lhs.hits == rhs.hits { return lhs.lastSeen > rhs.lastSeen }
            return lhs.hits > rhs.hits
        }
        if entries.count > maxEntriesPerDomain {
            entries = Array(entries.prefix(maxEntriesPerDomain))
        }
        domain.entries = entries
        domain.updatedAt = now
        save(domain)
        enforceByteBudget()
        return added
    }

    /// Memory entries that could explain a query, best first. The caller must
    /// still validate any returned name against the live page.
    public func suggest(
        host: String,
        role: String?,
        name: String?,
        fuzzy: Bool,
        limit: Int = 8,
        now: Date = Date()
    ) -> [MemoryEntry] {
        guard let domain = load(host: host, now: now) else { return [] }
        let wantedRole = role.map(SemanticLocator.canonicalRole)
        let needle = name.map(normalize).flatMap { $0.isEmpty ? nil : $0 }
        var scored: [(MemoryEntry, Double)] = []
        for entry in domain.entries {
            if let wantedRole, SemanticLocator.canonicalRole(entry.role) != wantedRole {
                continue
            }
            guard let needle else {
                scored.append((entry, 1))
                continue
            }
            let value = normalize(entry.name)
            if value == needle {
                scored.append((entry, 1))
            } else if value.contains(needle) || needle.contains(value) {
                scored.append((entry, 0.85))
            } else if fuzzy {
                let score = SemanticLocator.similarity(needle, value)
                if score >= 0.72 { scored.append((entry, score)) }
            }
        }
        scored.sort { lhs, rhs in
            if lhs.1 == rhs.1 { return lhs.0.hits > rhs.0.hits }
            return lhs.1 > rhs.1
        }
        return scored.prefix(max(1, limit)).map(\.0)
    }

    // MARK: - Mutation

    @discardableResult
    public func forget(host: String) -> Bool {
        guard let file = fileURL(host: host),
              manager.fileExists(atPath: file.path)
        else { return false }
        try? manager.removeItem(at: file)
        return true
    }

    @discardableResult
    public func forget(host: String, key: String) -> Bool {
        guard var domain = loadRaw(host: host) else { return false }
        let before = domain.entries.count
        domain.entries.removeAll { $0.key == key }
        guard domain.entries.count != before else { return false }
        if domain.entries.isEmpty {
            _ = forget(host: host)
        } else {
            save(domain)
        }
        return true
    }

    @discardableResult
    public func forgetAll() -> Int {
        let all = files()
        for file in all { try? manager.removeItem(at: file) }
        return all.count
    }

    public var count: Int { files().count }

    public var totalBytes: Int {
        files().reduce(0) { total, file in
            total + ((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    /// Prune expired entries from every domain. Called by `bt memory list` and
    /// after learning so a disabled feature cannot grow without bound.
    @discardableResult
    public func prune(now: Date = Date()) -> Int {
        var removed = 0
        for file in files() {
            guard let data = try? Data(contentsOf: file),
                  var domain = try? decoder.decode(SiteMemoryDomain.self, from: data)
            else { continue }
            let before = domain.entries.count
            domain.entries.removeAll { now.timeIntervalSince($0.lastSeen) > ttlSeconds }
            removed += before - domain.entries.count
            if domain.entries.isEmpty {
                try? manager.removeItem(at: file)
            } else if domain.entries.count != before {
                save(domain)
            }
        }
        return removed
    }

    // MARK: - Storage

    private func memoryEntry(for block: BeamBlock, now: Date = Date()) -> MemoryEntry? {
        let role = SemanticLocator.canonicalRole(block.role)
        guard ["link", "button", "textbox", "select", "checkbox", "radio", "file"].contains(role) else {
            return nil
        }
        let name = block.name.isEmpty ? block.text : block.name
        guard !name.isEmpty, name.count <= 200 else { return nil }
        let kind: MemoryKind = role == "link" ? .link : (role == "button" ? .button : .field)
        let href = role == "link" ? sanitizeURL(block.href) : nil
        return MemoryEntry(
            key: key(kind: kind, role: role, name: name, href: href, form: block.formKey),
            kind: kind,
            role: role,
            name: name,
            href: href,
            inputType: block.inputType,
            required: block.required,
            sensitive: block.sensitive == true ? true : nil,
            form: block.formKey,
            createdAt: now,
            lastSeen: now
        )
    }

    private func key(
        kind: MemoryKind,
        role: String,
        name: String,
        href: String?,
        form: String?
    ) -> String {
        let raw = [kind.rawValue, role, normalize(name), href ?? "", form ?? ""].joined(separator: "\u{1f}")
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func sanitizeURL(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        guard var components = URLComponents(string: raw) else { return nil }
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        return components.url?.absoluteString
    }

    private func loadRaw(host: String) -> SiteMemoryDomain? {
        guard let file = fileURL(host: host),
              let data = try? Data(contentsOf: file),
              let domain = try? decoder.decode(SiteMemoryDomain.self, from: data)
        else { return nil }
        return domain
    }

    private func save(_ domain: SiteMemoryDomain) {
        guard let file = fileURL(host: domain.host) else { return }
        guard let data = try? encoder.encode(domain) else { return }
        try? data.write(to: file, options: .atomic)
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func fileURL(host: String) -> URL? {
        guard !host.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data(host.lowercased().utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return directory.appendingPathComponent(digest + ".json")
    }

    private func files() -> [URL] {
        guard let contents = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return contents.filter { $0.pathExtension.lowercased() == "json" }
    }

    private func enforceByteBudget() {
        let all = files()
            .compactMap { url -> (URL, Int, Date)? in
                guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                      let size = values.fileSize
                else { return nil }
                return (url, size, values.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.2 < $1.2 }
        var total = all.reduce(0) { $0 + $1.1 }
        var index = 0
        while total > maxBytes, index < all.count {
            try? manager.removeItem(at: all[index].0)
            total -= all[index].1
            index += 1
        }
    }

    private func normalize(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\u{00a0}", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }
}
