import BlowtorchProtocol
import Foundation

/// One page in a multi-URL research run. Every result keeps the URL it came
/// from, even when its content duplicates an earlier page.
public struct CollectedPage: Equatable, Sendable {
    public var url: String
    public var finalURL: String
    public var status: String
    public var title: String
    public var httpStatus: Int?
    public var contentHash: String
    public var text: String
    public var blocks: [BeamBlock]
    public var truncated: Bool
    public var errorCode: String?
    public var errorMessage: String?
    public var elapsedMs: Int
    public var duplicateOf: String?
    public var session: String?
    public var kept: Bool

    public init(
        url: String,
        finalURL: String = "",
        status: String,
        title: String = "",
        httpStatus: Int? = nil,
        contentHash: String = "",
        text: String = "",
        blocks: [BeamBlock] = [],
        truncated: Bool = false,
        errorCode: String? = nil,
        errorMessage: String? = nil,
        elapsedMs: Int = 0,
        duplicateOf: String? = nil,
        session: String? = nil,
        kept: Bool = false
    ) {
        self.url = url
        self.finalURL = finalURL
        self.status = status
        self.title = title
        self.httpStatus = httpStatus
        self.contentHash = contentHash
        self.text = text
        self.blocks = blocks
        self.truncated = truncated
        self.errorCode = errorCode
        self.errorMessage = errorMessage
        self.elapsedMs = elapsedMs
        self.duplicateOf = duplicateOf
        self.session = session
        self.kept = kept
    }

    public var succeeded: Bool { status == "ok" }

    public var jsonObject: JSONObject {
        var object: JSONObject = [
            "url": .string(url),
            "final_url": .string(finalURL.isEmpty ? url : finalURL),
            "status": .string(status),
            "title": .string(title),
            "content_hash": .string(contentHash),
            "text": .string(text),
            "blocks": .array(blocks.map { .object($0.jsonObject) }),
            "block_count": .int(blocks.count),
            "truncated": .bool(truncated),
            "elapsed_ms": .int(elapsedMs),
            "kept": .bool(kept),
        ]
        if let httpStatus { object["http_status"] = .int(httpStatus) }
        if let errorCode { object["error_code"] = .string(errorCode) }
        if let errorMessage { object["error_message"] = .string(errorMessage) }
        if let duplicateOf { object["duplicate_of"] = .string(duplicateOf) }
        if let session { object["session"] = .string(session) }
        return object
    }

    /// A lightweight reference for the top-level `pages` list. The full blocks
    /// and text live once in `results`; summaries avoid tripling a large run's
    /// response size across pages/results/duplicates.
    public var summaryObject: JSONObject {
        var object: JSONObject = [
            "url": .string(url),
            "final_url": .string(finalURL.isEmpty ? url : finalURL),
            "status": .string(status),
            "title": .string(title),
            "content_hash": .string(contentHash),
            "block_count": .int(blocks.count),
            "truncated": .bool(truncated),
            "elapsed_ms": .int(elapsedMs),
            "kept": .bool(kept),
        ]
        if let httpStatus { object["http_status"] = .int(httpStatus) }
        if let errorCode { object["error_code"] = .string(errorCode) }
        if let errorMessage { object["error_message"] = .string(errorMessage) }
        if let duplicateOf { object["duplicate_of"] = .string(duplicateOf) }
        if let session { object["session"] = .string(session) }
        return object
    }
}

public struct CollectionReport: Equatable, Sendable {
    public var pages: [CollectedPage]
    public var elapsedMs: Int
    public var concurrency: Int

    public var results: [CollectedPage] { pages.filter { $0.succeeded && $0.duplicateOf == nil } }
    public var duplicates: [CollectedPage] { pages.filter { $0.duplicateOf != nil } }
    public var failures: [CollectedPage] { pages.filter { !$0.succeeded } }
    public var partial: Bool { !failures.isEmpty && !results.isEmpty }
    public var ok: Bool { !results.isEmpty }

    public var jsonObject: JSONObject {
        [
            "pages": .array(pages.map { .object($0.summaryObject) }),
            "results": .array(results.map { .object($0.jsonObject) }),
            "duplicates": .array(duplicates.map { .object($0.summaryObject) }),
            "failures": .array(failures.map { .object($0.summaryObject) }),
            "page_count": .int(pages.count),
            "result_count": .int(results.count),
            "duplicate_count": .int(duplicates.count),
            "failure_count": .int(failures.count),
            "partial": .bool(partial),
            "elapsed_ms": .int(elapsedMs),
            "concurrency": .int(concurrency),
        ]
    }
}

/// Deterministic text normalization and cross-page deduplication. The first
/// page to carry a normalized text wins; later pages keep their own URL and
/// point at the winner through `duplicate_of`.
public struct CollectionDeduplicator {
    private var seen: [String: String] = [:]

    public init() {}

    public mutating func mark(_ page: inout CollectedPage) {
        guard page.succeeded, !page.text.isEmpty else { return }
        let hash = CollectionText.hash(page.text)
        if let first = seen[hash] {
            page.duplicateOf = first
        } else {
            seen[hash] = page.url
        }
    }
}

public enum CollectionText {
    public static func text(from blocks: [BeamBlock], maxChars: Int) -> (text: String, truncated: Bool) {
        let raw = blocks.compactMap { block -> String? in
            let text = block.text.isEmpty ? block.name : block.text
            return text.isEmpty ? nil : text
        }.joined(separator: "\n")
        let collapsed = raw
            .split(whereSeparator: \.isNewline)
            .map { line in line.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard maxChars > 0, collapsed.count > maxChars else {
            return (collapsed, false)
        }
        return (String(collapsed.prefix(maxChars)), true)
    }

    public static func hash(_ text: String) -> String {
        ContentHash.hex(normalize(text))
    }

    public static func normalize(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\u{00a0}", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
    }
}
