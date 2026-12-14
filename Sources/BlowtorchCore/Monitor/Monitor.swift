import BlowtorchProtocol
import Foundation

/// One bounded monitoring condition. Polling stays client-driven: one daemon
/// request runs for at most its timeout and returns, never a background service.
public enum MonitorCondition: Equatable, Sendable {
    case text(String)
    case gone(String)
    case changed(block: String)
    case anyChange
    case url(String)
    case title(String)

    public var jsonObject: JSONObject {
        switch self {
        case .text(let text): return ["kind": .string("text"), "value": .string(text)]
        case .gone(let text): return ["kind": .string("gone"), "value": .string(text)]
        case .changed(let block): return ["kind": .string("changed"), "block": .string(block)]
        case .anyChange: return ["kind": .string("any_change")]
        case .url(let url): return ["kind": .string("url"), "value": .string(url)]
        case .title(let title): return ["kind": .string("title"), "value": .string(title)]
        }
    }

    public var description: String {
        switch self {
        case .text(let text): return "text \"\(text)\""
        case .gone(let text): return "no text \"\(text)\""
        case .changed(let block): return "block \(block) changed"
        case .anyChange: return "any page change"
        case .url(let url): return "url \(url)"
        case .title(let title): return "title \"\(title)\""
        }
    }
}

public struct MonitorBaseline: Equatable, Sendable {
    public var blocks: [BeamBlock]
    public var contentHash: String
    public var semanticHash: String
    public var url: String
    public var title: String

    public init(
        blocks: [BeamBlock],
        contentHash: String,
        semanticHash: String? = nil,
        url: String,
        title: String
    ) {
        self.blocks = blocks
        self.contentHash = contentHash
        self.semanticHash = semanticHash ?? BeamDocument(blocks: blocks, contentHash: contentHash).semanticHash
        self.url = url
        self.title = title
    }
}

public struct MonitorMatch: Equatable, Sendable {
    public var reason: String
    public var block: String?
    public var text: String?
    public var before: String?
    public var after: String?

    public var jsonObject: JSONObject {
        var object: JSONObject = ["reason": .string(reason)]
        if let block { object["block"] = .string(block) }
        if let text { object["text"] = .string(text) }
        if let before { object["before"] = .string(before) }
        if let after { object["after"] = .string(after) }
        return object
    }
}

public enum MonitorConditionEvaluator {
    public static func evaluate(
        _ condition: MonitorCondition,
        current: BeamDocument,
        url: String,
        title: String,
        baseline: MonitorBaseline
    ) -> MonitorMatch? {
        switch condition {
        case .text(let needle):
            guard !needle.isEmpty else { return nil }
            if let block = current.blocks.first(where: { matches($0, needle) }) {
                return MonitorMatch(
                    reason: "text",
                    block: block.id,
                    text: block.text.isEmpty ? block.name : block.text
                )
            }
            return nil

        case .gone(let needle):
            guard !needle.isEmpty else { return nil }
            let baselineHad = baseline.blocks.contains { matches($0, needle) }
            guard baselineHad else { return nil }
            guard !current.blocks.contains(where: { matches($0, needle) }) else { return nil }
            return MonitorMatch(reason: "gone", text: needle)

        case .changed(let block):
            guard let before = baseline.blocks.first(where: { $0.id == block }) else {
                // The baseline never had the block: any current block is not a
                // change, so wait for one to appear under that id.
                guard let after = current.blocks.first(where: { $0.id == block }) else { return nil }
                return MonitorMatch(
                    reason: "changed",
                    block: block,
                    before: nil,
                    after: fingerprint(after)
                )
            }
            guard let after = current.blocks.first(where: { $0.id == block }) else {
                return MonitorMatch(
                    reason: "changed",
                    block: block,
                    before: fingerprint(before),
                    after: nil
                )
            }
            let left = fingerprint(before)
            let right = fingerprint(after)
            guard left != right else { return nil }
            return MonitorMatch(reason: "changed", block: block, before: left, after: right)

        case .anyChange:
            guard current.semanticHash != baseline.semanticHash else { return nil }
            return MonitorMatch(reason: "any_change")

        case .url(let wanted):
            guard !wanted.isEmpty else { return nil }
            guard url.caseInsensitiveCompare(wanted) == .orderedSame else { return nil }
            return MonitorMatch(reason: "url", before: baseline.url, after: url)

        case .title(let wanted):
            guard !wanted.isEmpty else { return nil }
            guard title.range(of: wanted, options: .caseInsensitive) != nil else { return nil }
            return MonitorMatch(reason: "title", before: baseline.title, after: title)
        }
    }

    public static func fingerprint(_ block: BeamBlock) -> String {
        var parts: [String] = [block.role, block.text, block.name, block.value ?? ""]
        if let href = block.href { parts.append(href) }
        if let checked = block.checked { parts.append("checked=\(checked)") }
        if let selected = block.selected { parts.append("selected=\(selected)") }
        if let expanded = block.expanded { parts.append("expanded=\(expanded)") }
        if let pressed = block.pressed { parts.append("pressed=\(pressed)") }
        if let disabled = block.disabled { parts.append("disabled=\(disabled)") }
        if let validity = block.validity { parts.append("validity=\(validity)") }
        return parts.joined(separator: "\u{1f}")
    }

    public static func matches(_ block: BeamBlock, _ text: String) -> Bool {
        let haystack = [block.text, block.name, block.value ?? ""].joined(separator: "\n")
        return haystack.range(of: text, options: .caseInsensitive) != nil
    }
}
