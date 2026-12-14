import Foundation

/// One statement in a `.btl` batch script. The format is line-oriented: a line
/// is either a `@directive` or one `bt` verb with its arguments and flags.
public struct ScriptStatement: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// `@name arg arg` — a default that applies to later commands.
        case directive(name: String, arguments: [String])
        /// `verb arg --flag value` — reuses the same parser as the CLI.
        case command(tokens: [String])
    }

    public var line: Int
    public var text: String
    public var kind: Kind
    /// The file a statement came from. Nil for the top-level script.
    public var source: String?

    public init(line: Int, text: String, kind: Kind, source: String? = nil) {
        self.line = line
        self.text = text
        self.kind = kind
        self.source = source
    }
}

public enum ScriptParseError: Error, Equatable, Sendable {
    case malformed(line: Int, message: String)
}

extension ScriptParseError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .malformed(let line, let message): return "line \(line): \(message)"
        }
    }
}

/// A tiny shell-like tokenizer plus line parser for `.btl` scripts. Directives
/// are kept separate from commands so the runner can apply defaults before it
/// hands a command line back to `ArgumentParser`.
public enum Script {
    public static func parse(_ source: String) throws -> [ScriptStatement] {
        var statements: [ScriptStatement] = []
        let lines = source.components(separatedBy: .newlines)
        for (offset, raw) in lines.enumerated() {
            let number = offset + 1
            let tokens = try tokenize(raw, line: number)
            guard let first = tokens.first else { continue }
            let text = raw.trimmingCharacters(in: .whitespaces)
            if first.hasPrefix("@") {
                let name = String(first.dropFirst())
                guard !name.isEmpty else {
                    throw ScriptParseError.malformed(line: number, message: "directive needs a name")
                }
                statements.append(ScriptStatement(
                    line: number,
                    text: text,
                    kind: .directive(name: name, arguments: Array(tokens.dropFirst()))
                ))
            } else {
                statements.append(ScriptStatement(line: number, text: text, kind: .command(tokens: tokens)))
            }
        }
        return statements
    }

    /// Split one line into tokens. Double and single quotes group whitespace; a
    /// backslash escapes the next character inside double quotes and outside
    /// quotes. A `#` at the start of a token begins a comment.
    public static func tokenize(_ input: String, line: Int = 1) throws -> [String] {
        var tokens: [String] = []
        var current = ""
        var hasCurrent = false
        var quote: Character?

        func flush() {
            if hasCurrent {
                tokens.append(current)
                current = ""
                hasCurrent = false
            }
        }

        var index = input.startIndex
        while index < input.endIndex {
            let character = input[index]
            if let active = quote {
                if character == active {
                    quote = nil
                } else if character == "\\", active == "\"" {
                    let next = input.index(after: index)
                    guard next < input.endIndex else {
                        throw ScriptParseError.malformed(line: line, message: "dangling escape")
                    }
                    current.append(input[next])
                    hasCurrent = true
                    index = next
                } else {
                    current.append(character)
                    hasCurrent = true
                }
            } else {
                switch character {
                case " ", "\t":
                    flush()
                case "\"", "'":
                    quote = character
                    hasCurrent = true
                case "\\":
                    let next = input.index(after: index)
                    guard next < input.endIndex else {
                        throw ScriptParseError.malformed(line: line, message: "dangling escape")
                    }
                    current.append(input[next])
                    hasCurrent = true
                    index = next
                case "#":
                    if hasCurrent {
                        current.append(character)
                        hasCurrent = true
                    } else {
                        return tokens
                    }
                default:
                    current.append(character)
                    hasCurrent = true
                }
            }
            index = input.index(after: index)
        }

        if quote != nil {
            throw ScriptParseError.malformed(line: line, message: "unterminated quote")
        }
        flush()
        return tokens
    }

    /// Replace `$name` and `${name}` in every token. Unknown variables are left
    /// alone so a literal `$` still reaches the page.
    public static func substitute(_ tokens: [String], variables: [String: String]) -> [String] {
        tokens.map { substitute($0, variables: variables) }
    }

    public static func substitute(_ token: String, variables: [String: String]) -> String {
        var out = ""
        var index = token.startIndex
        while index < token.endIndex {
            let character = token[index]
            guard character == "$" else {
                out.append(character)
                index = token.index(after: index)
                continue
            }
            let next = token.index(after: index)
            guard next < token.endIndex else {
                out.append(character)
                break
            }
            if token[next] == "{" {
                let closing = token.index(after: next)
                guard let end = token[closing...].firstIndex(of: "}") else {
                    out.append(contentsOf: token[index...])
                    break
                }
                let name = String(token[closing..<end])
                if let value = variables[name] {
                    out += value
                } else {
                    out += "${\(name)}"
                }
                index = token.index(after: end)
                continue
            }
            var end = next
            while end < token.endIndex, token[end].isLetter || token[end].isNumber || token[end] == "_" {
                end = token.index(after: end)
            }
            let name = String(token[next..<end])
            if name.isEmpty {
                out.append(character)
                index = next
            } else if let value = variables[name] {
                out += value
                index = end
            } else {
                out += "$" + name
                index = end
            }
        }
        return out
    }

    /// The string a `.btl` capture or condition uses for a response field.
    public static func capture(_ response: JSONObject?, field: String) -> String? {
        guard let value = response?[field] else { return nil }
        switch value {
        case .null: return nil
        case .string(let text): return text
        case .int(let number): return String(number)
        case .double(let number): return String(number)
        case .bool(let flag): return flag ? "true" : "false"
        case .array, .object:
            guard let data = try? JSONEncoder().encode(value),
                  let text = String(data: data, encoding: .utf8)
            else { return nil }
            return text
        }
    }

    /// The text an assertion or condition should inspect: the response's
    /// explicit `text`, then its block texts, then its markdown.
    public static func responseText(_ response: JSONObject?) -> String {
        guard let response else { return "" }
        if let text = response["text"]?.stringValue, !text.isEmpty { return text }
        if let blocks = response["blocks"]?.arrayValue {
            let joined = blocks.compactMap { block -> String? in
                guard let object = block.objectValue else { return nil }
                let text = object["text"]?.stringValue ?? ""
                let name = object["name"]?.stringValue ?? ""
                return text.isEmpty ? name : text
            }.joined(separator: "\n")
            if !joined.isEmpty { return joined }
        }
        return response["markdown"]?.stringValue ?? ""
    }
}

/// Variables and the last response a `.btl` runner threads between lines.
public struct ScriptContext: Equatable, Sendable {
    public var variables: [String: String]
    public var lastResponse: JSONObject?
    public var lastOK: Bool?
    public var lastVerb: String?
    public var lastLine: Int?

    public init(
        variables: [String: String] = [:],
        lastResponse: JSONObject? = nil,
        lastOK: Bool? = nil,
        lastVerb: String? = nil,
        lastLine: Int? = nil
    ) {
        self.variables = variables
        self.lastResponse = lastResponse
        self.lastOK = lastOK
        self.lastVerb = lastVerb
        self.lastLine = lastLine
    }
}

/// Deterministic conditions for `@if`. Not a programming language: a fixed
/// vocabulary over the last response and the variable table.
public enum ScriptCondition {
    public static func evaluate(_ arguments: [String], context: ScriptContext) -> Bool {
        guard let head = arguments.first?.lowercased() else { return false }
        let rest = Array(arguments.dropFirst())
        switch head {
        case "ok", "success":
            return context.lastOK == true
        case "failed", "failure":
            return context.lastOK == false
        case "text":
            let needle = rest.joined(separator: " ")
            return !needle.isEmpty && Script.responseText(context.lastResponse).range(of: needle, options: .caseInsensitive) != nil
        case "no-text", "without-text":
            let needle = rest.joined(separator: " ")
            return !needle.isEmpty && Script.responseText(context.lastResponse).range(of: needle, options: .caseInsensitive) == nil
        case "url":
            return compare(field: "url", rest: rest, context: context)
        case "title":
            return compare(field: "title", rest: rest, context: context)
        case "status":
            guard let wanted = rest.first, let value = context.lastResponse?["status"]?.intValue else { return false }
            return String(value) == wanted
        case "resolved":
            return context.lastResponse?["resolved"]?.boolValue == true
        case "ambiguous":
            return context.lastResponse?["ambiguous"]?.boolValue == true
        case "var":
            return variableCondition(rest, context: context)
        default:
            return false
        }
    }

    private static func compare(field: String, rest: [String], context: ScriptContext) -> Bool {
        guard let value = context.lastResponse?[field]?.stringValue else { return false }
        guard let first = rest.first else { return false }
        if ["contains", "equals", "matches", "==", "!="].contains(first.lowercased()) {
            let wanted = rest.dropFirst().joined(separator: " ")
            switch first.lowercased() {
            case "equals", "==": return value.caseInsensitiveCompare(wanted) == .orderedSame
            case "!=": return value.caseInsensitiveCompare(wanted) != .orderedSame
            case "matches":
                return value.range(of: wanted, options: [.regularExpression, .caseInsensitive]) != nil
            default: return value.range(of: wanted, options: .caseInsensitive) != nil
            }
        }
        let wanted = rest.joined(separator: " ")
        return value.range(of: wanted, options: .caseInsensitive) != nil
    }

    private static func variableCondition(_ rest: [String], context: ScriptContext) -> Bool {
        guard let name = rest.first else { return false }
        let value = context.variables[name]
        guard rest.count >= 2 else { return value != nil }
        let op = rest[1].lowercased()
        let wanted = rest.dropFirst(2).joined(separator: " ")
        switch op {
        case "exists": return value != nil
        case "missing", "absent": return value == nil
        case "equals", "==", "is": return value == wanted
        case "not-equals", "!=", "is-not": return value != wanted
        case "contains": return value?.range(of: wanted, options: .caseInsensitive) != nil
        default: return false
        }
    }
}

public struct ScriptAssertionFailure: Equatable, Sendable {
    public var message: String
    public var hint: String?

    public init(message: String, hint: String? = nil) {
        self.message = message
        self.hint = hint
    }
}

/// Assertions inspect the response of the command immediately before them.
/// They never touch the network on their own.
public enum ScriptAssertion {
    public static func check(_ arguments: [String], response: JSONObject?) -> ScriptAssertionFailure? {
        guard let head = arguments.first?.lowercased() else {
            return ScriptAssertionFailure(message: "assert needs a condition", hint: "assert text \"Welcome\"")
        }
        let rest = Array(arguments.dropFirst())
        switch head {
        case "ok":
            return response?["ok"]?.boolValue == true
                ? nil
                : ScriptAssertionFailure(message: "expected the previous command to succeed")
        case "failed":
            return response?["ok"]?.boolValue == false
                ? nil
                : ScriptAssertionFailure(message: "expected the previous command to fail")
        case "text":
            let needle = rest.joined(separator: " ")
            guard !needle.isEmpty else {
                return ScriptAssertionFailure(message: "assert text needs text", hint: "assert text \"Welcome\"")
            }
            return Script.responseText(response).range(of: needle, options: .caseInsensitive) != nil
                ? nil
                : ScriptAssertionFailure(message: "text not found: \(needle)", hint: "run read before asserting on page text")
        case "no-text":
            let needle = rest.joined(separator: " ")
            guard !needle.isEmpty else {
                return ScriptAssertionFailure(message: "assert no-text needs text")
            }
            return Script.responseText(response).range(of: needle, options: .caseInsensitive) == nil
                ? nil
                : ScriptAssertionFailure(message: "text is still present: \(needle)")
        case "url":
            return fieldCheck("url", rest, response, label: "URL")
        case "title":
            return fieldCheck("title", rest, response, label: "title")
        case "status":
            guard let wanted = rest.first, let value = response?["status"]?.intValue else {
                return ScriptAssertionFailure(message: "assert status needs a numeric status")
            }
            return String(value) == wanted
                ? nil
                : ScriptAssertionFailure(message: "status is \(value), expected \(wanted)")
        case "resolved":
            return response?["resolved"]?.boolValue == true
                ? nil
                : ScriptAssertionFailure(message: "the semantic target was not resolved")
        case "ambiguous":
            return response?["ambiguous"]?.boolValue == true
                ? nil
                : ScriptAssertionFailure(message: "the semantic target was not ambiguous")
        case "blocks", "total-blocks":
            guard let wanted = rest.first.flatMap(Int.init),
                  let total = response?["total_blocks"]?.intValue
            else {
                return ScriptAssertionFailure(message: "assert blocks needs a number")
            }
            return total == wanted
                ? nil
                : ScriptAssertionFailure(message: "page has \(total) block(s), expected \(wanted)")
        case "field":
            guard rest.count >= 3 else {
                return ScriptAssertionFailure(message: "assert field needs a key and value")
            }
            let key = rest[0]
            let wanted = rest.dropFirst(2).joined(separator: " ")
            let actual = Script.capture(response, field: key) ?? ""
            return actual == wanted
                ? nil
                : ScriptAssertionFailure(message: "\(key) is \"\(actual)\", expected \"\(wanted)\"")
        case "nonempty":
            guard let key = rest.first else {
                return ScriptAssertionFailure(message: "assert nonempty needs a field")
            }
            let actual = Script.capture(response, field: key) ?? ""
            return actual.isEmpty
                ? ScriptAssertionFailure(message: "field \(key) is empty")
                : nil
        default:
            return ScriptAssertionFailure(message: "unknown assertion '\(head)'", hint: "assert text|no-text|url|title|status|blocks|field|nonempty|resolved|ambiguous|ok|failed")
        }
    }

    private static func fieldCheck(
        _ field: String,
        _ rest: [String],
        _ response: JSONObject?,
        label: String
    ) -> ScriptAssertionFailure? {
        guard let value = response?[field]?.stringValue else {
            return ScriptAssertionFailure(message: "the previous command returned no \(label)")
        }
        guard let first = rest.first else {
            return ScriptAssertionFailure(message: "assert \(field) needs a value")
        }
        let op = first.lowercased()
        let wanted = ["contains", "equals", "matches", "==", "!="].contains(op)
            ? rest.dropFirst().joined(separator: " ")
            : rest.joined(separator: " ")
        let matches: Bool
        switch op {
        case "equals", "==": matches = value.caseInsensitiveCompare(wanted) == .orderedSame
        case "!=": matches = value.caseInsensitiveCompare(wanted) != .orderedSame
        case "matches": matches = value.range(of: wanted, options: [.regularExpression, .caseInsensitive]) != nil
        default: matches = value.range(of: wanted, options: .caseInsensitive) != nil
        }
        return matches
            ? nil
            : ScriptAssertionFailure(message: "\(label) is \"\(value)\", expected \"\(wanted)\"")
    }
}
