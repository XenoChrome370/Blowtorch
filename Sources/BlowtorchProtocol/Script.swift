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

    public init(line: Int, text: String, kind: Kind) {
        self.line = line
        self.text = text
        self.kind = kind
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
}
