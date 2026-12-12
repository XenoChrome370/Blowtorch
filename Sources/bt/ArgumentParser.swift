import Foundation

public enum OutputFormat: String, CaseIterable, Sendable {
    case json
    case ndjson
    case markdown
    case text
    case outline
    case human

    public var isMachine: Bool {
        self == .json || self == .ndjson
    }
}

public struct GlobalOptions: Equatable, Sendable {
    public var format: OutputFormat?
    public var quiet = false
    public var noColor = false
    public var yes = false
    public var dry = false
    public var timeout: TimeInterval?

    public init() {}

    public func effectiveFormat(stdoutIsTTY: Bool) -> OutputFormat {
        if let format { return format }
        return stdoutIsTTY ? .human : .json
    }
}

public struct Invocation: Equatable, Sendable {
    public var verb: String?
    public var arguments: [String] = []
    public var flags: [String: String] = [:]
    public var global = GlobalOptions()
    public var helpRequested = false
    public var versionRequested = false

    public init() {}

    public func flag(_ name: String) -> Bool {
        flags[name] == "true"
    }

    public func value(_ name: String) -> String? {
        guard let value = flags[name], value != "true" else { return nil }
        return value
    }
}

public enum ParseError: Error, Equatable, Sendable {
    case message(String)

    public var message: String {
        switch self {
        case .message(let text): return text
        }
    }
}

public enum ArgumentParser {
    public static func parse(_ arguments: [String]) throws -> Invocation {
        var invocation = Invocation()
        var positionals: [String] = []
        var index = 0

        while index < arguments.count {
            let token = arguments[index]
            if token == "--" {
                positionals.append(contentsOf: arguments[(index + 1)...])
                break
            }
            if token == "-h" {
                invocation.flags["--help"] = "true"
                index += 1
                continue
            }
            if token.hasPrefix("--") {
                var name = token
                var value: String?
                if let equals = token.firstIndex(of: "=") {
                    name = String(token[..<equals])
                    value = String(token[token.index(after: equals)...])
                }
                guard CommandTable.allFlagNames.contains(name) else {
                    throw ParseError.message("unknown flag '\(name)'")
                }
                if value == nil, CommandTable.valueFlags.contains(name) {
                    index += 1
                    guard index < arguments.count else {
                        throw ParseError.message("flag '\(name)' needs a value")
                    }
                    value = arguments[index]
                }
                invocation.flags[name] = value ?? "true"
            } else if token.hasPrefix("-"), token != "-" {
                throw ParseError.message("unknown flag '\(token)'")
            } else {
                positionals.append(token)
            }
            index += 1
        }

        if !positionals.isEmpty {
            invocation.verb = positionals[0]
            invocation.arguments = Array(positionals.dropFirst())
        }

        invocation.global.quiet = invocation.flag("--quiet")
        invocation.global.noColor = invocation.flag("--no-color")
        invocation.global.yes = invocation.flag("--yes")
        invocation.global.dry = invocation.flag("--dry")
        invocation.helpRequested = invocation.flag("--help")
        invocation.versionRequested = invocation.flag("--version")

        if invocation.flag("--json") {
            invocation.global.format = .json
        }
        if let raw = invocation.value("--format") {
            guard let format = OutputFormat(rawValue: raw) else {
                throw ParseError.message(
                    "--format must be one of \(OutputFormat.allCases.map(\.rawValue).joined(separator: ", "))"
                )
            }
            invocation.global.format = format
        }
        if let raw = invocation.value("--timeout") {
            guard let seconds = parseDuration(raw) else {
                throw ParseError.message("--timeout must look like 250ms, 8s, or 1.5s")
            }
            invocation.global.timeout = seconds
        }
        return invocation
    }

    public static func parseDuration(_ text: String) -> TimeInterval? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasSuffix("ms") {
            guard let value = Double(trimmed.dropLast(2)), value > 0 else { return nil }
            return value / 1000
        }
        if trimmed.hasSuffix("s") {
            guard let value = Double(trimmed.dropLast()), value > 0 else { return nil }
            return value
        }
        if trimmed.hasSuffix("m") {
            guard let value = Double(trimmed.dropLast()), value > 0 else { return nil }
            return value * 60
        }
        guard let value = Double(trimmed), value > 0 else { return nil }
        return value
    }
}
