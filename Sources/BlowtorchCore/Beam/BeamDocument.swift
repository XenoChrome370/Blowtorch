import BlowtorchProtocol
import CryptoKit
import Foundation

public enum BeamError: Error, Equatable, Sendable {
    case badPattern(String)
    case unknownCursor(String)
}

/// One node the extractor walked, before Swift assigns a stable block id.
public struct RawNode: Codable, Equatable, Sendable {
    public var key: String
    public var role: String
    public var text: String
    public var name: String
    public var level: Int?
    public var href: String?
    public var value: String?
    public var options: [String]?

    public init(
        key: String,
        role: String,
        text: String,
        name: String = "",
        level: Int? = nil,
        href: String? = nil,
        value: String? = nil,
        options: [String]? = nil
    ) {
        self.key = key
        self.role = role
        self.text = text
        self.name = name
        self.level = level
        self.href = href
        self.value = value
        self.options = options
    }
}

public struct BeamBlock: Codable, Equatable, Sendable {
    public var id: String
    public var key: String
    public var role: String
    public var text: String
    public var name: String
    public var level: Int?
    public var href: String?
    public var value: String?
    public var options: [String]

    public init(
        id: String,
        key: String,
        role: String,
        text: String,
        name: String,
        level: Int? = nil,
        href: String? = nil,
        value: String? = nil,
        options: [String] = []
    ) {
        self.id = id
        self.key = key
        self.role = role
        self.text = text
        self.name = name
        self.level = level
        self.href = href
        self.value = value
        self.options = options
    }

    public var outlineRole: String {
        if role == "heading", let level { return "h\(level)" }
        return role
    }

    public var jsonObject: JSONObject {
        [
            "id": .string(id),
            "role": .string(role),
            "text": .string(text),
            "name": .string(name),
            "level": level.map(JSONValue.int) ?? .null,
            "href": href.map(JSONValue.string) ?? .null,
            "value": value.map(JSONValue.string) ?? .null,
            "options": .array(options.map(JSONValue.string)),
        ]
    }

    public var outlineLine: String {
        var columns = [id, outlineRole]
        let label = name.isEmpty ? text : name
        if !label.isEmpty { columns.append(label) }
        if let href, !href.isEmpty {
            columns.append(href)
        } else if let value, !value.isEmpty, value != label {
            columns.append(value)
        }
        return columns
            .map { $0.replacingOccurrences(of: "\t", with: " ") }
            .joined(separator: "  ")
    }

    public var markdownBody: String {
        switch role {
        case "heading":
            let marks = String(repeating: "#", count: min(max(level ?? 1, 1), 6))
            return "\(marks) \(text)"
        case "listitem":
            return "- \(text)"
        case "link":
            let label = (text.isEmpty ? name : text).replacingOccurrences(of: "]", with: "\\]")
            if let href, !href.isEmpty { return "[\(label)](\(href))" }
            return label
        case "button", "textbox", "select", "file", "checkbox", "radio", "dialog":
            let label = name.isEmpty ? text : name
            var line = "[\(role)] \(label)"
            if let value, !value.isEmpty, value != label { line += " = \(value)" }
            return line
        default:
            return text
        }
    }
}

public struct BeamMatch: Equatable, Sendable {
    public var id: String
    public var line: String

    public var jsonObject: JSONObject {
        [
            "block": .string(id),
            "line": .string(line),
        ]
    }
}

/// A page of blocks, addressed by stable ids. The same walk assigns the same
/// `b1`, `b2`, … ids, so a re-read of an unchanged page keeps every address.
public struct BeamDocument: Codable, Equatable, Sendable {
    public static let outlineRoles: Set<String> = [
        "heading", "link", "button", "textbox", "select", "file", "checkbox", "radio", "dialog",
    ]

    public var blocks: [BeamBlock]
    public var contentHash: String
    public var html: String

    public init(blocks: [BeamBlock], contentHash: String, html: String = "") {
        self.blocks = blocks
        self.contentHash = contentHash
        self.html = html
    }

    public static let empty = BeamDocument(blocks: [], contentHash: ContentHash.hex(""), html: "")

    public static func assemble(_ nodes: [RawNode], html: String = "") -> BeamDocument {
        let blocks = nodes.enumerated().map { index, node in
            BeamBlock(
                id: "b\(index + 1)",
                key: node.key,
                role: node.role,
                text: node.text,
                name: node.name,
                level: node.level,
                href: node.href,
                value: node.value,
                options: node.options ?? []
            )
        }
        return BeamDocument(
            blocks: blocks,
            contentHash: ContentHash.hex(blocks.map(\.text).joined(separator: "\n")),
            html: html
        )
    }

    public func block(_ id: String) -> BeamBlock? {
        blocks.first { $0.id == id }
    }

    public func window(cursor: String?, maxBlocks: Int) throws -> BeamWindow {
        try slice(blocks, cursor: cursor, maxBlocks: maxBlocks, total: blocks.count)
    }

    public func outlineWindow(cursor: String?, maxBlocks: Int) throws -> BeamWindow {
        let rows = blocks.filter { Self.outlineRoles.contains($0.role) }
        return try slice(rows, cursor: cursor, maxBlocks: maxBlocks, total: rows.count)
    }

    public func find(query: String, regex: Bool, cursor: String?, maxMatches: Int) throws -> BeamFindResult {
        let expression: NSRegularExpression?
        if regex {
            do {
                expression = try NSRegularExpression(pattern: query, options: [.caseInsensitive])
            } catch {
                throw BeamError.badPattern(query)
            }
        } else {
            expression = nil
        }

        var matched: [BeamBlock] = []
        for block in blocks {
            let haystack = [block.text, block.name, block.href ?? ""].joined(separator: "\n")
            let hit: Bool
            if let expression {
                let range = NSRange(haystack.startIndex..., in: haystack)
                hit = expression.firstMatch(in: haystack, options: [], range: range) != nil
            } else {
                hit = haystack.range(of: query, options: [.caseInsensitive]) != nil
            }
            if hit { matched.append(block) }
        }

        let start = try Self.startIndex(in: matched, cursor: cursor)
        let limit = max(1, maxMatches)
        let end = min(matched.count, start + limit)
        let window = Array(matched[start..<end])
        let truncated = end < matched.count
        return BeamFindResult(
            matches: window.map { BeamMatch(id: $0.id, line: Self.contextLine($0)) },
            truncated: truncated,
            totalMatches: matched.count,
            cursor: truncated ? window.last?.id : nil
        )
    }

    private func slice(_ source: [BeamBlock], cursor: String?, maxBlocks: Int, total: Int) throws -> BeamWindow {
        let start = try Self.startIndex(in: source, cursor: cursor)
        let limit = max(1, maxBlocks)
        let end = min(source.count, start + limit)
        let window = Array(source[start..<end])
        let truncated = end < source.count
        let markdown = window.map { "<!-- \($0.id) -->\n\($0.markdownBody)" }.joined(separator: "\n\n")
        let text = window.map { $0.text.isEmpty ? $0.name : $0.text }.joined(separator: "\n")
        let outline = window
            .filter { Self.outlineRoles.contains($0.role) }
            .map(\.outlineLine)
        return BeamWindow(
            blocks: window,
            truncated: truncated,
            totalBlocks: total,
            cursor: truncated ? window.last?.id : nil,
            markdown: markdown,
            text: text,
            outline: outline
        )
    }

    private static func startIndex(in source: [BeamBlock], cursor: String?) throws -> Int {
        guard let cursor else { return 0 }
        guard let index = source.firstIndex(where: { $0.id == cursor }) else {
            throw BeamError.unknownCursor(cursor)
        }
        return source.index(after: index)
    }

    private static func contextLine(_ block: BeamBlock) -> String {
        let raw = block.text.isEmpty ? block.name : block.text
        let collapsed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if collapsed.count <= 200 { return collapsed }
        return String(collapsed.prefix(200))
    }
}

public struct BeamWindow: Equatable, Sendable {
    public var blocks: [BeamBlock]
    public var truncated: Bool
    public var totalBlocks: Int
    public var cursor: String?
    public var markdown: String
    public var text: String
    public var outline: [String]

    public var jsonFields: JSONObject {
        [
            "truncated": .bool(truncated),
            "total_blocks": .int(totalBlocks),
            "cursor": cursor.map(JSONValue.string) ?? .null,
            "markdown": .string(markdown),
            "text": .string(text),
            "outline": .array(outline.map(JSONValue.string)),
            "blocks": .array(blocks.map { .object($0.jsonObject) }),
        ]
    }
}

public struct BeamFindResult: Equatable, Sendable {
    public var matches: [BeamMatch]
    public var truncated: Bool
    public var totalMatches: Int
    public var cursor: String?

    public var jsonFields: JSONObject {
        let lines = matches.map(\.line)
        return [
            "truncated": .bool(truncated),
            "total_blocks": .int(totalMatches),
            "cursor": cursor.map(JSONValue.string) ?? .null,
            "matches": .array(matches.map { .object($0.jsonObject) }),
            "text": .string(lines.joined(separator: "\n")),
            "outline": .array(matches.map { .string("\($0.id)  \($0.line)") }),
        ]
    }
}

enum ContentHash {
    static func hex(_ text: String) -> String {
        hex(Data(text.utf8))
    }

    static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
