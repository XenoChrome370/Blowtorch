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
    /// Repeated value flags, in order (e.g. `--header` more than once).
    public var values: [String: [String]] = [:]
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

    /// All occurrences of a repeated value flag.
    public func repeated(_ name: String) -> [String] {
        values[name] ?? []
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
                if let value, CommandTable.valueFlags.contains(name) {
                    invocation.values[name, default: []].append(value)
                }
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
        let multiplier: Double
        let number: String
        if trimmed.hasSuffix("ms") {
            multiplier = 0.001
            number = String(trimmed.dropLast(2))
        } else if trimmed.hasSuffix("s") {
            multiplier = 1
            number = String(trimmed.dropLast())
        } else if trimmed.hasSuffix("m") {
            multiplier = 60
            number = String(trimmed.dropLast())
        } else {
            multiplier = 1
            number = trimmed
        }
        guard let value = Double(number), value.isFinite, value > 0 else { return nil }
        // Keep every downstream Int/UInt64 conversion finite. A day is well
        // beyond any browser deadline while still bounding the arithmetic.
        return min(value * multiplier, 86_400)
    }

    /// Parse byte sizes such as `64mb`, `1gb`, or a bare count.
    public static func parseByteSize(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let units: [(String, Int)] = [("gb", 1 << 30), ("mb", 1 << 20), ("kb", 1 << 10), ("b", 1)]
        for (suffix, multiplier) in units where trimmed.hasSuffix(suffix) {
            guard let value = Double(trimmed.dropLast(suffix.count)),
                  value.isFinite, value > 0
            else { return nil }
            let bytes = value * Double(multiplier)
            guard bytes <= Double(Int.max) else { return nil }
            return Int(bytes)
        }
        guard let value = Double(trimmed), value.isFinite, value > 0,
              value <= Double(Int.max)
        else { return nil }
        return Int(value)
    }

    /// Parse a CPU ceiling such as `10%` or `25`.
    public static func parsePercent(_ text: String) -> Double? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasSuffix("%") { trimmed.removeLast() }
        guard let value = Double(trimmed), value.isFinite, value > 0 else { return nil }
        return min(value, 100_000)
    }
}
