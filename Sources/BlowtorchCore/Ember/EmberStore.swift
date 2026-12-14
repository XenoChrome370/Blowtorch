import BlowtorchProtocol
import CryptoKit
import Foundation

/// One cached page: the serialized DOM and the extracted beam. Entries are
/// addressed by URL on disk; the content hash records what version of the page
/// was stored.
public struct EmberEntry: Codable, Equatable, Sendable {
    public var url: String
    public var title: String
    public var contentHash: String
    public var storedAt: Date
    public var html: String
    public var blocks: [BeamBlock]
    public var bytes: Int
    /// The nozzle that produced this entry; nil for URL-only reads.
    public var nozzle: String?
    /// Form boundaries captured with the blocks.
    public var forms: [RawForm]

    public init(
        url: String,
        title: String = "",
        contentHash: String,
        storedAt: Date = Date(),
        html: String,
        blocks: [BeamBlock],
        bytes: Int = 0,
        nozzle: String? = nil,
        forms: [RawForm] = []
    ) {
        self.url = url
        self.title = title
        self.contentHash = contentHash
        self.storedAt = storedAt
        self.html = html
        self.blocks = blocks
        self.bytes = bytes
        self.nozzle = nozzle
        self.forms = forms
    }

    private enum CodingKeys: String, CodingKey {
        case url, title, contentHash, storedAt, html, blocks, bytes, nozzle, forms
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decode(String.self, forKey: .url)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        contentHash = try container.decode(String.self, forKey: .contentHash)
        storedAt = try container.decode(Date.self, forKey: .storedAt)
        html = try container.decode(String.self, forKey: .html)
        blocks = try container.decode([BeamBlock].self, forKey: .blocks)
        bytes = try container.decodeIfPresent(Int.self, forKey: .bytes) ?? 0
        nozzle = try container.decodeIfPresent(String.self, forKey: .nozzle)
        forms = try container.decodeIfPresent([RawForm].self, forKey: .forms) ?? []
    }

    public var document: BeamDocument {
        BeamDocument(blocks: blocks, contentHash: contentHash, html: html, forms: forms)
    }

    public var summary: EmberSummary {
        EmberSummary(
            url: url,
            contentHash: contentHash,
            storedAt: storedAt,
            blocks: blocks.count,
            bytes: bytes,
            nozzle: nozzle
        )
    }
}

public struct EmberSummary: Equatable, Sendable {
    public var url: String
    public var contentHash: String
    public var storedAt: Date
    public var blocks: Int
    public var bytes: Int
    public var nozzle: String?

    public var ageSeconds: Double { max(0, Date().timeIntervalSince(storedAt)) }

    public var jsonObject: JSONObject {
        [
            "url": .string(url),
            "content_hash": .string(contentHash),
            "stored_at": .double(storedAt.timeIntervalSince1970),
            "age_seconds": .double(ageSeconds),
            "blocks": .int(blocks),
            "bytes": .int(bytes),
            "nozzle": nozzle.map(JSONValue.string) ?? .null,
        ]
    }
}

/// The warm page cache. One JSON file per URL, evicted oldest-first so the
/// directory stays inside the configured count and byte ceilings.
public final class EmberStore {
    public let directory: URL
    public var maxBytes: Int
    public var maxCount: Int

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

    public init(directory: URL, maxBytes: Int = 32 * 1024 * 1024, maxCount: Int = 128) {
        self.directory = directory
        self.maxBytes = maxBytes
        self.maxCount = maxCount
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    // MARK: - Lookup

    public func entry(forURL url: String) -> EmberEntry? {
        guard let data = try? Data(contentsOf: fileURL(forURL: url)) else { return nil }
        return try? decoder.decode(EmberEntry.self, from: data)
    }

    public func document(forURL url: String) -> BeamDocument? {
        entry(forURL: url)?.document
    }

    public func list() -> [EmberSummary] {
        files().compactMap { file in
            guard let data = try? Data(contentsOf: file.url),
                  let entry = try? decoder.decode(EmberEntry.self, from: data)
            else { return nil }
            var summary = entry.summary
            summary.bytes = file.bytes
            return summary
        }
        .sorted { $0.storedAt > $1.storedAt }
    }

    // MARK: - Mutation

    @discardableResult
    public func store(
        _ document: BeamDocument,
        url: String,
        title: String = "",
        nozzle: String? = nil
    ) -> EmberEntry {
        var entry = EmberEntry(
            url: url,
            title: title,
            contentHash: document.contentHash,
            html: document.html,
            blocks: document.blocks,
            nozzle: nozzle,
            forms: document.forms
        )
        if let data = try? encoder.encode(entry) {
            entry.bytes = data.count
            if let sized = try? encoder.encode(entry) {
                try? sized.write(to: fileURL(forURL: url), options: .atomic)
                try? manager.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: fileURL(forURL: url).path
                )
            }
        }
        prune()
        return entry
    }

    @discardableResult
    public func drop(url: String) -> Bool {
        let file = fileURL(forURL: url)
        guard manager.fileExists(atPath: file.path) else { return false }
        try? manager.removeItem(at: file)
        return true
    }

    @discardableResult
    public func dropAll() -> Int {
        let all = files()
        for file in all { try? manager.removeItem(at: file.url) }
        return all.count
    }

    // MARK: - Status

    public var count: Int { files().count }

    public var totalBytes: Int { files().reduce(0) { $0 + $1.bytes } }

    // MARK: - Eviction

    private func prune() {
        var all = files().sorted { $0.modifiedAt < $1.modifiedAt }
        var total = all.reduce(0) { $0 + $1.bytes }
        while !all.isEmpty, all.count > maxCount || total > maxBytes {
            let oldest = all.removeFirst()
            total -= oldest.bytes
            try? manager.removeItem(at: oldest.url)
        }
    }

    private struct FileInfo {
        var url: URL
        var bytes: Int
        var modifiedAt: Date
    }

    private func files() -> [FileInfo] {
        guard let contents = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return contents.compactMap { url in
            guard url.pathExtension.lowercased() == "json" else { return nil }
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize,
                  let modified = values.contentModificationDate
            else { return nil }
            return FileInfo(url: url, bytes: size, modifiedAt: modified)
        }
    }

    private func fileURL(forURL url: String) -> URL {
        directory.appendingPathComponent(Self.key(forURL: url) + ".json")
    }

    private static func key(forURL url: String) -> String {
        SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
