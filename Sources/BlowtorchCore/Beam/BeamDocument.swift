import BlowtorchProtocol
import CryptoKit
import Darwin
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
    // Accessibility and form metadata, best effort from native DOM/ARIA state.
    public var description: String?
    public var label: String?
    public var placeholder: String?
    public var inputType: String?
    public var required: Bool?
    public var disabled: Bool?
    public var checked: Bool?
    public var selected: Bool?
    public var expanded: Bool?
    public var pressed: Bool?
    public var readOnly: Bool?
    public var sensitive: Bool?
    public var formKey: String?
    public var submit: Bool?
    public var validity: String?
    public var validationMessage: String?
    public var filled: Bool?
    public var missing: Bool?
    public var modal: Bool?

    public init(
        key: String,
        role: String,
        text: String,
        name: String = "",
        level: Int? = nil,
        href: String? = nil,
        value: String? = nil,
        options: [String]? = nil,
        description: String? = nil,
        label: String? = nil,
        placeholder: String? = nil,
        inputType: String? = nil,
        required: Bool? = nil,
        disabled: Bool? = nil,
        checked: Bool? = nil,
        selected: Bool? = nil,
        expanded: Bool? = nil,
        pressed: Bool? = nil,
        readOnly: Bool? = nil,
        sensitive: Bool? = nil,
        formKey: String? = nil,
        submit: Bool? = nil,
        validity: String? = nil,
        validationMessage: String? = nil,
        filled: Bool? = nil,
        missing: Bool? = nil,
        modal: Bool? = nil
    ) {
        self.key = key
        self.role = role
        self.text = text
        self.name = name
        self.level = level
        self.href = href
        self.value = value
        self.options = options
        self.description = description
        self.label = label
        self.placeholder = placeholder
        self.inputType = inputType
        self.required = required
        self.disabled = disabled
        self.checked = checked
        self.selected = selected
        self.expanded = expanded
        self.pressed = pressed
        self.readOnly = readOnly
        self.sensitive = sensitive
        self.formKey = formKey
        self.submit = submit
        self.validity = validity
        self.validationMessage = validationMessage
        self.filled = filled
        self.missing = missing
        self.modal = modal
    }
}

/// A form boundary the extractor saw. Fields and submit controls stay ordinary
/// beam blocks; grouping is by `formKey` so every form row is still addressable
/// by its stable block id.
public struct RawForm: Codable, Equatable, Sendable {
    public var key: String
    public var id: String?
    public var name: String?
    public var action: String?
    public var method: String?

    public init(
        key: String,
        id: String? = nil,
        name: String? = nil,
        action: String? = nil,
        method: String? = nil
    ) {
        self.key = key
        self.id = id
        self.name = name
        self.action = action
        self.method = method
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
    // Best-effort semantic metadata. Absent means "unknown" for accessibility
    // state, not "false"; only booleans the DOM actually exposes are set.
    public var description: String?
    public var label: String?
    public var placeholder: String?
    public var inputType: String?
    public var required: Bool?
    public var disabled: Bool?
    public var checked: Bool?
    public var selected: Bool?
    public var expanded: Bool?
    public var pressed: Bool?
    public var readOnly: Bool?
    public var sensitive: Bool?
    public var formKey: String?
    public var submit: Bool?
    public var validity: String?
    public var validationMessage: String?
    public var filled: Bool?
    public var missing: Bool?
    public var modal: Bool?

    public init(
        id: String,
        key: String,
        role: String,
        text: String,
        name: String,
        level: Int? = nil,
        href: String? = nil,
        value: String? = nil,
        options: [String] = [],
        description: String? = nil,
        label: String? = nil,
        placeholder: String? = nil,
        inputType: String? = nil,
        required: Bool? = nil,
        disabled: Bool? = nil,
        checked: Bool? = nil,
        selected: Bool? = nil,
        expanded: Bool? = nil,
        pressed: Bool? = nil,
        readOnly: Bool? = nil,
        sensitive: Bool? = nil,
        formKey: String? = nil,
        submit: Bool? = nil,
        validity: String? = nil,
        validationMessage: String? = nil,
        filled: Bool? = nil,
        missing: Bool? = nil,
        modal: Bool? = nil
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
        self.description = description
        self.label = label
        self.placeholder = placeholder
        self.inputType = inputType
        self.required = required
        self.disabled = disabled
        self.checked = checked
        self.selected = selected
        self.expanded = expanded
        self.pressed = pressed
        self.readOnly = readOnly
        self.sensitive = sensitive
        self.formKey = formKey
        self.submit = submit
        self.validity = validity
        self.validationMessage = validationMessage
        self.filled = filled
        self.missing = missing
        self.modal = modal
    }

    public var outlineRole: String {
        if role == "heading", let level { return "h\(level)" }
        return role
    }

    public var jsonObject: JSONObject {
        var object: JSONObject = [
            "id": .string(id),
            "role": .string(role),
            "text": .string(text),
            "name": .string(name),
            "level": level.map(JSONValue.int) ?? .null,
            "href": href.map(JSONValue.string) ?? .null,
            "value": value.map(JSONValue.string) ?? .null,
            "options": .array(options.map(JSONValue.string)),
        ]
        // Only emit semantic keys that carry state, so ordinary paragraphs keep
        // their existing wire shape and size.
        if let description, !description.isEmpty { object["description"] = .string(description) }
        if let label, !label.isEmpty, label != name { object["label"] = .string(label) }
        if let placeholder, !placeholder.isEmpty { object["placeholder"] = .string(placeholder) }
        if let inputType, !inputType.isEmpty { object["input_type"] = .string(inputType) }
        if let required { object["required"] = .bool(required) }
        if let disabled { object["disabled"] = .bool(disabled) }
        if let checked { object["checked"] = .bool(checked) }
        if let selected { object["selected"] = .bool(selected) }
        if let expanded { object["expanded"] = .bool(expanded) }
        if let pressed { object["pressed"] = .bool(pressed) }
        if let readOnly { object["readonly"] = .bool(readOnly) }
        if let sensitive { object["sensitive"] = .bool(sensitive) }
        if let formKey { object["form"] = .string(formKey) }
        if let submit, submit { object["submit"] = .bool(true) }
        if let validity, validity != "valid" { object["validity"] = .string(validity) }
        if let validationMessage, !validationMessage.isEmpty { object["validation_message"] = .string(validationMessage) }
        if let filled, filled { object["filled"] = .bool(true) }
        if let missing, missing { object["missing"] = .bool(true) }
        if let modal, modal { object["modal"] = .bool(true) }
        return object
    }

    /// State suffix for the one-line outline. Empty when the control has no
    /// exposed state.
    public var stateLabel: String {
        var states: [String] = []
        if required == true { states.append("required") }
        if checked == true { states.append("checked") }
        if selected == true { states.append("selected") }
        if expanded == true { states.append("expanded") }
        if pressed == true { states.append("pressed") }
        if disabled == true { states.append("disabled") }
        if validity == "invalid" { states.append("invalid") }
        return states.isEmpty ? "" : " [\(states.joined(separator: ","))]"
    }

    public var outlineLine: String {
        var columns = [id, outlineRole]
        let base = name.isEmpty ? text : name
        let label = base + stateLabel
        if !label.isEmpty { columns.append(label) }
        if let href, !href.isEmpty {
            columns.append(href)
        } else if let value, !value.isEmpty, value != base {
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
    /// Form boundaries seen by the same DOM walk. Old ember entries decode with
    /// an empty list.
    public var forms: [RawForm]

    public init(
        blocks: [BeamBlock],
        contentHash: String,
        html: String = "",
        forms: [RawForm] = []
    ) {
        self.blocks = blocks
        self.contentHash = contentHash
        self.html = html
        self.forms = forms
    }

    private enum CodingKeys: String, CodingKey {
        case blocks, contentHash, html, forms
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        blocks = try container.decode([BeamBlock].self, forKey: .blocks)
        contentHash = try container.decode(String.self, forKey: .contentHash)
        html = try container.decodeIfPresent(String.self, forKey: .html) ?? ""
        forms = try container.decodeIfPresent([RawForm].self, forKey: .forms) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(blocks, forKey: .blocks)
        try container.encode(contentHash, forKey: .contentHash)
        try container.encode(html, forKey: .html)
        try container.encode(forms, forKey: .forms)
    }

    public static let empty = BeamDocument(blocks: [], contentHash: ContentHash.hex(""), html: "")

    public static func assemble(_ nodes: [RawNode], forms: [RawForm] = [], html: String = "") -> BeamDocument {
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
                options: node.options ?? [],
                description: node.description,
                label: node.label,
                placeholder: node.placeholder,
                inputType: node.inputType,
                required: node.required,
                disabled: node.disabled,
                checked: node.checked,
                selected: node.selected,
                expanded: node.expanded,
                pressed: node.pressed,
                readOnly: node.readOnly,
                sensitive: node.sensitive,
                formKey: node.formKey,
                submit: node.submit,
                validity: node.validity,
                validationMessage: node.validationMessage,
                filled: node.filled,
                missing: node.missing,
                modal: node.modal
            )
        }
        return BeamDocument(
            blocks: blocks,
            contentHash: ContentHash.hex(blocks.map(\.text).joined(separator: "\n")),
            html: html,
            forms: forms
        )
    }

    public func block(_ id: String) -> BeamBlock? {
        blocks.first { $0.id == id }
    }

    /// A content hash that includes interactive state, for monitors that need
    /// to notice a checkbox or validity change. The stored `contentHash` keeps
    /// its v1.0 meaning (block text only) for Ember/Flicker compatibility.
    public var semanticHash: String {
        ContentHash.hex(blocks.map { block in
            let required = block.required.map { "r\($0)" } ?? ""
            let disabled = block.disabled.map { "d\($0)" } ?? ""
            let checked = block.checked.map { "c\($0)" } ?? ""
            let selected = block.selected.map { "s\($0)" } ?? ""
            let expanded = block.expanded.map { "e\($0)" } ?? ""
            let pressed = block.pressed.map { "p\($0)" } ?? ""
            let components: [String] = [
                block.role, block.text, block.name, block.href ?? "", block.value ?? "",
                required, disabled, checked, selected, expanded, pressed,
                block.validity ?? "",
            ]
            return components.joined(separator: "\u{1f}")
        }.joined(separator: "\u{1e}"))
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
        let limit = Self.pageLimit(maxMatches)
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
        let limit = Self.pageLimit(maxBlocks)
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

    /// Bound an untrusted page size before `start + limit` can overflow. The cap
    /// is far above any real page window while keeping the arithmetic and the
    /// response size finite.
    private static func pageLimit(_ requested: Int) -> Int {
        min(max(1, requested), 100_000)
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

    /// Hash a file in fixed-size chunks. POSIX read into one reusable buffer
    /// avoids Foundation's autoreleased `Data` chunks accumulating in a long
    /// request task (which can leave tens of MB of freed allocator pages).
    static func hex(fileAt url: URL) -> String? {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var hasher = SHA256()
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                buffer.withUnsafeBytes { raw in
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: raw.prefix(count)))
                }
                continue
            }
            if count < 0, errno == EINTR { continue }
            if count < 0 { return nil }
            break
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
