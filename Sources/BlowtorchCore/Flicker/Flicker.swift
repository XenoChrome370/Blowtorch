import BlowtorchProtocol
import Foundation

/// One line of a change set: an added, removed, or modified block. `text`
/// carries block ids in the human form; the structured array carries them too.
public struct BeamChange: Equatable, Sendable {
    /// `+` added, `-` removed, `~` modified.
    public var op: String
    public var block: String
    public var text: String

    public init(op: String, block: String, text: String) {
        self.op = op
        self.block = block
        self.text = text
    }

    public var jsonObject: JSONObject {
        ["op": .string(op), "block": .string(block), "text": .string(text)]
    }
}

public struct ChangeSet: Equatable, Sendable {
    public var changes: [BeamChange]
    public var added: Int
    public var removed: Int
    public var changed: Int
    public var unchanged: Int

    public init(
        changes: [BeamChange],
        added: Int,
        removed: Int,
        changed: Int,
        unchanged: Int
    ) {
        self.changes = changes
        self.added = added
        self.removed = removed
        self.changed = changed
        self.unchanged = unchanged
    }

    public var isEmpty: Bool { changes.isEmpty }

    public var text: String {
        changes.map { "\($0.op) \($0.block)  \($0.text)" }.joined(separator: "\n")
    }

    public var jsonFields: JSONObject {
        [
            "added": .int(added),
            "removed": .int(removed),
            "changed": .int(changed),
            "unchanged": .int(unchanged),
            "diff": .array(changes.map { .object($0.jsonObject) }),
            "diff_text": .string(text),
        ]
    }
}

/// Change detection between two beams of the same page.
///
/// Matching is content-first: identical blocks are consumed as unchanged, then a
/// block at the same index with the same role whose text moved is reported as a
/// modification, and everything left is an add or a remove. This survives small
/// DOM shifts better than matching on positional block keys alone.
public enum Flicker {
    public static func diff(old: [BeamBlock], new: [BeamBlock]) -> ChangeSet {
        var used = Array(repeating: false, count: old.count)
        var matchedNew = Array(repeating: false, count: new.count)
        var changes: [BeamChange] = []
        var added = 0
        var removed = 0
        var changed = 0
        var unchanged = 0

        func signature(_ block: BeamBlock) -> String {
            let href = block.href ?? ""
            let value = block.value ?? ""
            let options = block.options.joined(separator: "\u{1F}")
            let required = block.required.map { required in "r\(required)" } ?? ""
            let disabled = block.disabled.map { disabled in "d\(disabled)" } ?? ""
            let checked = block.checked.map { checked in "c\(checked)" } ?? ""
            let selected = block.selected.map { selected in "s\(selected)" } ?? ""
            let expanded = block.expanded.map { expanded in "e\(expanded)" } ?? ""
            let pressed = block.pressed.map { pressed in "p\(pressed)" } ?? ""
            let validity = block.validity ?? ""

            var parts: [String] = []
            parts.reserveCapacity(13)
            parts.append(block.role)
            parts.append(block.text)
            parts.append(block.name)
            parts.append(href)
            parts.append(value)
            parts.append(options)
            parts.append(required)
            parts.append(disabled)
            parts.append(checked)
            parts.append(selected)
            parts.append(expanded)
            parts.append(pressed)
            parts.append(validity)
            return parts.joined(separator: "\u{1E}")
        }

        let oldSignatures = old.map(signature)

        // Pass 1 — exact matches regardless of position.
        for (newIndex, block) in new.enumerated() {
            let sig = signature(block)
            if let oldIndex = oldSignatures.indices.first(where: { !used[$0] && oldSignatures[$0] == sig }) {
                used[oldIndex] = true
                matchedNew[newIndex] = true
                unchanged += 1
            }
        }

        // Pass 2 — same index, same role, different text: a modification.
        for (newIndex, block) in new.enumerated() where !matchedNew[newIndex] {
            if newIndex < old.count, !used[newIndex], old[newIndex].role == block.role {
                used[newIndex] = true
                matchedNew[newIndex] = true
                changed += 1
                let merged = tokenDiff(
                    old: old[newIndex].text.isEmpty ? old[newIndex].name : old[newIndex].text,
                    new: block.text.isEmpty ? block.name : block.text
                )
                changes.append(BeamChange(op: "~", block: block.id, text: merged))
            }
        }

        // Pass 3 — anything new is an addition.
        for (newIndex, block) in new.enumerated() where !matchedNew[newIndex] {
            added += 1
            changes.append(BeamChange(
                op: "+",
                block: block.id,
                text: block.text.isEmpty ? block.name : block.text
            ))
        }

        // Everything old and unused was removed.
        for (oldIndex, block) in old.enumerated() where !used[oldIndex] {
            removed += 1
            changes.append(BeamChange(
                op: "-",
                block: block.id,
                text: block.text.isEmpty ? block.name : block.text
            ))
        }

        return ChangeSet(
            changes: changes,
            added: added,
            removed: removed,
            changed: changed,
            unchanged: unchanged
        )
    }

    /// Word-level diff. Removed tokens appear as `{-…-}` and added tokens as
    /// `{+…+}`, with unchanged words kept in place for context.
    public static func tokenDiff(old: String, new: String) -> String {
        let a = tokens(old)
        let b = tokens(new)
        guard !a.isEmpty || !b.isEmpty else { return "" }
        if a == b { return a.joined(separator: " ") }
        if a.isEmpty { return "{+\(b.joined(separator: " "))+}" }
        if b.isEmpty { return "{-\(a.joined(separator: " "))-}" }
        // Keep the table bounded for pathological blocks.
        if a.count * b.count > 250_000 {
            return "{-\(a.joined(separator: " "))-} {+\(b.joined(separator: " "))+}"
        }

        let table = lcsTable(a, b)
        var segments: [String] = []
        var pendingMinus: [String] = []
        var pendingPlus: [String] = []

        func flush() {
            if !pendingMinus.isEmpty {
                segments.append("{-\(pendingMinus.joined(separator: " "))-}")
                pendingMinus.removeAll()
            }
            if !pendingPlus.isEmpty {
                segments.append("{+\(pendingPlus.joined(separator: " "))+}")
                pendingPlus.removeAll()
            }
        }

        var i = 0
        var j = 0
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, a[i] == b[j] {
                flush()
                segments.append(a[i])
                i += 1
                j += 1
            } else if j < b.count, (i == a.count || table[i][j + 1] >= table[i + 1][j]) {
                pendingPlus.append(b[j])
                j += 1
            } else {
                pendingMinus.append(a[i])
                i += 1
            }
        }
        flush()
        return segments.joined(separator: " ")
    }

    private static func tokens(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func lcsTable(_ a: [String], _ b: [String]) -> [[Int]] {
        var table = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                table[i][j] = a[i] == b[j]
                    ? table[i + 1][j + 1] + 1
                    : max(table[i + 1][j], table[i][j + 1])
            }
        }
        return table
    }
}

/// The validators a server sent for the current document.
public struct HttpValidators: Equatable, Sendable {
    public var etag: String?
    public var lastModified: String?

    public init(etag: String? = nil, lastModified: String? = nil) {
        self.etag = etag
        self.lastModified = lastModified
    }

    public init(headers: [String: String]) {
        var etag: String?
        var lastModified: String?
        for (key, value) in headers {
            switch key.lowercased() {
            case "etag": etag = value
            case "last-modified": lastModified = value
            default: break
            }
        }
        self.etag = etag
        self.lastModified = lastModified
    }

    public var isEmpty: Bool { etag == nil && lastModified == nil }

    public var headers: [String: String] {
        var result: [String: String] = [:]
        if let etag { result["If-None-Match"] = etag }
        if let lastModified { result["If-Modified-Since"] = lastModified }
        return result
    }

    public var kind: String? {
        if etag != nil { return "etag" }
        if lastModified != nil { return "last-modified" }
        return nil
    }
}

public enum ChangeCheck: Equatable, Sendable {
    case unchanged(checked: String)
    case changed(checked: String)
    /// No validators were available, so no conditional request was warranted.
    case unknown
    /// The conditional request itself failed; the caller can fall back locally.
    case unreachable

    public var state: String {
        switch self {
        case .unchanged: return "unchanged"
        case .changed: return "changed"
        case .unknown, .unreachable: return "unknown"
        }
    }
}

/// The cheap pre-check: one conditional request. A 304 means the page did not
/// change, so the daemon can answer without reloading or extracting anything.
public enum ConditionalProbe {
    public static func check(
        url: URL,
        validators: HttpValidators,
        session: URLSession = .shared
    ) async -> ChangeCheck {
        guard let kind = validators.kind else { return .unknown }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        for (name, value) in validators.headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .unknown }
            if http.statusCode == 304 {
                return .unchanged(checked: kind)
            }
            return .changed(checked: kind)
        } catch {
            return .unreachable
        }
    }
}
