import BlowtorchProtocol
import Foundation

/// A fixture that answers the main document instead of the network.
public struct FlueMock: Codable, Equatable, Sendable {
    public var pattern: String
    public var path: String

    public init(pattern: String, path: String) {
        self.pattern = pattern
        self.path = path
    }

    public var jsonObject: JSONObject {
        ["pattern": .string(pattern), "path": .string(path)]
    }
}

/// Per-session request control.
///
/// WebKit exposes no public request interceptor, so `--block` compiles a real
/// content-rule list (sub-resources are blocked in the network layer), `--mock`
/// answers the main document from a local file, and `--header` applies to
/// daemon-side fetches. That is the honest subset of the roadmap's Flue.
public enum Flue {
    /// Compile a glob pattern into a WebKit content-rule list that blocks
    /// matching sub-resource requests. The document itself is never blocked.
    public static func blockRuleJSON(pattern: String) -> String {
        let filter = urlFilter(for: pattern)
        let trigger: JSONObject = [
            "url-filter": .string(filter),
            "resource-type": .array([
                "image", "style-sheet", "script", "font", "raw", "svg-document", "media",
            ].map(JSONValue.string)),
        ]
        let rule: JSONObject = [
            "trigger": .object(trigger),
            "action": .object(["type": .string("block")]),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(JSONValue.array([.object(rule)])),
              let text = String(data: data, encoding: .utf8)
        else { return "[]" }
        return text
    }

    /// A glob over the whole URL. `*` matches any run of characters.
    public static func matches(_ url: URL, pattern: String) -> Bool {
        globMatches(pattern, haystack: url.absoluteString)
    }

    public static func matches(_ urlString: String, pattern: String) -> Bool {
        globMatches(pattern, haystack: urlString)
    }

    static func urlFilter(for pattern: String) -> String {
        ".*" + regexGlob(pattern)
    }

    private static func globMatches(_ pattern: String, haystack: String) -> Bool {
        let regex = "^.*" + regexGlob(pattern) + ".*$"
        guard let expression = try? NSRegularExpression(pattern: regex, options: [.caseInsensitive]) else {
            return false
        }
        let range = NSRange(haystack.startIndex..., in: haystack)
        return expression.firstMatch(in: haystack, options: [], range: range) != nil
    }

    private static func regexGlob(_ pattern: String) -> String {
        var out = ""
        for character in pattern {
            if character == "*" {
                out += ".*"
            } else {
                out += NSRegularExpression.escapedPattern(for: String(character))
            }
        }
        return out
    }

    /// Parse a `Name: value` header argument.
    public static func parseHeader(_ raw: String) -> (name: String, value: String)? {
        guard let colon = raw.firstIndex(of: ":") else { return nil }
        let name = raw[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
        let value = raw[raw.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return (name, value)
    }
}
