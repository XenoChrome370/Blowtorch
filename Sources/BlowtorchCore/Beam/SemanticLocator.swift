import BlowtorchProtocol
import Foundation

/// A semantic target an agent describes instead of a discovered block id.
/// Roles are normalized: `combobox`/`listbox` fold into `select`,
/// `textfield`/`input`/`searchbox` into `textbox`, and `switch` into `checkbox`.
public struct SemanticQuery: Equatable, Sendable {
    public var role: String?
    public var name: String?
    public var text: String?
    public var href: String?
    public var fuzzy: Bool
    public var max: Int
    /// Explicit zero-based selection when the caller intentionally disambiguates.
    public var nth: Int?

    public init(
        role: String? = nil,
        name: String? = nil,
        text: String? = nil,
        href: String? = nil,
        fuzzy: Bool = false,
        max: Int = 20,
        nth: Int? = nil
    ) {
        self.role = role
        self.name = name
        self.text = text
        self.href = href
        self.fuzzy = fuzzy
        self.max = max
        self.nth = nth
    }

    public var isEmpty: Bool {
        (role?.isEmpty ?? true) && (name?.isEmpty ?? true)
            && (text?.isEmpty ?? true) && (href?.isEmpty ?? true)
    }

    public var jsonObject: JSONObject {
        [
            "role": role.map(JSONValue.string) ?? .null,
            "name": name.map(JSONValue.string) ?? .null,
            "text": text.map(JSONValue.string) ?? .null,
            "href": href.map(JSONValue.string) ?? .null,
            "fuzzy": .bool(fuzzy),
            "nth": nth.map(JSONValue.int) ?? .null,
        ]
    }
}

public struct SemanticCandidate: Equatable, Sendable {
    public var block: BeamBlock
    /// 1.0 for an exact normalized match; below 1.0 only when fuzzy was asked for.
    public var score: Double
    public var match: String

    public init(block: BeamBlock, score: Double, match: String) {
        self.block = block
        self.score = score
        self.match = match
    }

    public var jsonObject: JSONObject {
        var object = block.jsonObject
        object["score"] = .double((score * 1000).rounded() / 1000)
        object["match"] = .string(match)
        object["line"] = .string(block.outlineLine)
        return object
    }
}

public struct SemanticResolution: Equatable, Sendable {
    public var query: SemanticQuery
    /// The chosen target. Nil when nothing matched or the match was ambiguous.
    public var resolved: BeamBlock?
    /// Every candidate that qualified, exact first then fuzzy by score.
    public var candidates: [SemanticCandidate]
    /// Near misses are reported only when nothing exact matched and fuzzy was
    /// not requested. They are never actionable.
    public var nearMisses: [SemanticCandidate]
    public var ambiguous: Bool
    /// How many elements qualified before the `max` window was applied.
    public var totalCandidates: Int
    public var selectedBy: String?
    /// Optionally supplied by the memory fallback after live validation.
    public var source: String?
    public var memoryKey: String?

    public init(
        query: SemanticQuery,
        resolved: BeamBlock? = nil,
        candidates: [SemanticCandidate] = [],
        nearMisses: [SemanticCandidate] = [],
        ambiguous: Bool = false,
        totalCandidates: Int = 0,
        selectedBy: String? = nil,
        source: String? = nil,
        memoryKey: String? = nil
    ) {
        self.query = query
        self.resolved = resolved
        self.candidates = candidates
        self.nearMisses = nearMisses
        self.ambiguous = ambiguous
        self.totalCandidates = totalCandidates
        self.selectedBy = selectedBy
        self.source = source
        self.memoryKey = memoryKey
    }

    public var jsonFields: JSONObject {
        var fields: JSONObject = [
            "query": .object(query.jsonObject),
            "resolved": .bool(resolved != nil),
            "ambiguous": .bool(ambiguous),
            "matches": .array(candidates.map { .object($0.jsonObject) }),
            "count": .int(candidates.count),
            "total_matches": .int(totalCandidates),
            "near_misses": .array(nearMisses.map { .object($0.jsonObject) }),
        ]
        if let resolved {
            fields["block"] = .string(resolved.id)
            fields["role"] = .string(resolved.role)
            fields["name"] = .string(resolved.name)
            fields["text"] = .string(resolved.text)
            if let href = resolved.href { fields["href"] = .string(href) }
        } else {
            fields["block"] = .null
        }
        if let selectedBy { fields["selected_by"] = .string(selectedBy) }
        if let source { fields["source"] = .string(source) }
        if let memoryKey { fields["memory_key"] = .string(memoryKey) }
        return fields
    }
}

/// Resolves intent (role + accessible name) against the same beam the block ids
/// address. Exact normalized matches win. Fuzzy matching is opt-in and near
/// misses are disclosed but never acted on.
public enum SemanticLocator {
    public static func resolve(
        _ query: SemanticQuery,
        in document: BeamDocument
    ) -> SemanticResolution {
        guard !query.isEmpty else {
            return SemanticResolution(query: query)
        }
        let wantedRole = query.role.map(canonicalRole)
        let nameNeedle = query.name.map(normalize)
        let textNeedle = query.text.map(normalize)
        let hrefNeedle = query.href?.lowercased()

        var exact: [SemanticCandidate] = []
        var fuzzy: [SemanticCandidate] = []
        var near: [SemanticCandidate] = []

        for block in document.blocks {
            if let wantedRole {
                guard canonicalRole(block.role) == wantedRole else { continue }
            }
            if let hrefNeedle, (block.href ?? "").lowercased().contains(hrefNeedle) == false {
                continue
            }

            var exactScore: Double?
            if nameNeedle == nil && textNeedle == nil {
                exactScore = 1
            } else {
                var scores: [Double] = []
                if let nameNeedle {
                    scores.append(matchScore(needle: nameNeedle, fields: nameFields(block)))
                }
                if let textNeedle {
                    scores.append(matchScore(needle: textNeedle, fields: [block.text, block.name]))
                }
                if scores.allSatisfy({ $0 >= 1 }) { exactScore = 1 }
                if exactScore == nil {
                    let best = scores.max() ?? 0
                    if query.fuzzy, best >= 0.72 {
                        fuzzy.append(SemanticCandidate(
                            block: block,
                            score: best,
                            match: best >= 1 ? "exact" : "fuzzy"
                        ))
                    } else if best >= 0.5 {
                        near.append(SemanticCandidate(block: block, score: best, match: "near"))
                    }
                    continue
                }
            }
            if exactScore != nil {
                exact.append(SemanticCandidate(block: block, score: 1, match: "exact"))
            }
        }

        exact.sort { $0.block.id.localizedStandardCompare($1.block.id) == .orderedAscending }
        fuzzy.sort { lhs, rhs in
            if lhs.score == rhs.score {
                return lhs.block.id.localizedStandardCompare(rhs.block.id) == .orderedAscending
            }
            return lhs.score > rhs.score
        }
        near.sort { $0.score > $1.score }

        let qualifying = exact.isEmpty ? fuzzy : exact
        let limited = Array(qualifying.prefix(max(1, query.max)))
        var resolution = SemanticResolution(
            query: query,
            candidates: limited,
            nearMisses: exact.isEmpty && fuzzy.isEmpty ? Array(near.prefix(5)) : [],
            totalCandidates: qualifying.count
        )

        if let nth = query.nth {
            guard qualifying.indices.contains(nth) else { return resolution }
            resolution.resolved = qualifying[nth].block
            resolution.selectedBy = "nth"
            resolution.ambiguous = qualifying.count > 1
            return resolution
        }

        if qualifying.count == 1, let only = qualifying.first {
            resolution.resolved = only.block
            resolution.selectedBy = exact.isEmpty ? "fuzzy" : "exact"
            return resolution
        }
        if qualifying.count > 1 {
            resolution.ambiguous = true
        }
        return resolution
    }

    public static func canonicalRole(_ raw: String) -> String {
        let role = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch role {
        case "textfield", "text-field", "input", "searchbox", "search-field", "textarea", "contenteditable":
            return "textbox"
        case "combobox", "listbox", "dropdown", "option-list":
            return "select"
        case "switch", "toggle":
            return "checkbox"
        case "anchor", "hyperlink":
            return "link"
        case "img", "image":
            return "image"
        case "alertdialog", "modal":
            return "dialog"
        case "h1", "h2", "h3", "h4", "h5", "h6":
            return "heading"
        default:
            return role
        }
    }

    private static func nameFields(_ block: BeamBlock) -> [String] {
        [block.name, block.label ?? "", block.placeholder ?? "", block.description ?? "", block.text]
    }

    private static func matchScore(needle: String, fields: [String]) -> Double {
        let values = fields.map(normalize).filter { !$0.isEmpty }
        guard !values.isEmpty else { return 0 }
        if values.contains(needle) { return 1 }
        var best = 0.0
        for value in values {
            if value.contains(needle) || needle.contains(value) {
                best = max(best, 0.88)
                continue
            }
            let needleTokens = Set(needle.split(separator: " ").map(String.init))
            let valueTokens = Set(value.split(separator: " ").map(String.init))
            if !needleTokens.isEmpty, !valueTokens.isEmpty {
                let overlap = Double(needleTokens.intersection(valueTokens).count)
                let union = Double(needleTokens.union(valueTokens).count)
                best = max(best, 0.8 * (overlap / union))
            }
            best = max(best, 0.8 * similarity(needle, value))
        }
        return best
    }

    private static func normalize(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\u{00a0}", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    /// Normalized Levenshtein similarity in 0...1. Bounded to short strings in
    /// practice; the beam never contains tokens this long.
    static func similarity(_ lhs: String, _ rhs: String) -> Double {
        let left = Array(lhs)
        let right = Array(rhs)
        if left.isEmpty || right.isEmpty { return 0 }
        if left.count > 400 || right.count > 400 { return 0 }
        var previous = Array(0...right.count)
        var current = previous
        for i in 1...left.count {
            current[0] = i
            for j in 1...right.count {
                let cost = left[i - 1] == right[j - 1] ? 0 : 1
                current[j] = min(
                    previous[j] + 1,
                    min(current[j - 1] + 1, previous[j - 1] + cost)
                )
            }
            swap(&previous, &current)
        }
        let distance = Double(previous[right.count])
        return 1 - distance / Double(max(left.count, right.count))
    }
}
