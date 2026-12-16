import BlowtorchProtocol
import BlowtorchClient
import Foundation

/// Runs a `.btl` batch script. One command per line, `@directives` set defaults
/// and control flow, the first unexpected failure stops the run with that
/// command's exit code and line number, and every response is printed as one
/// NDJSON object augmented with provenance.
///
/// This is a small deterministic language, not a general programming language:
/// there is no expression evaluator and no code execution.
enum ScriptRunner {
    static let maxIncludeDepth = 8
    static let maxRetries = 10

    private static let sessionVerbs: Set<String> = [
        "read", "outline", "find", "click", "fill", "select", "press", "upload",
        "wait-for", "back", "forward", "reload", "goto", "look", "spark", "solder",
        "cookies", "storage", "headers", "flicker", "flame", "snuff", "monitor",
        "locate", "act", "forms", "diagnose", "watch",
    ]

    typealias Sender = (WireRequest) throws -> JSONObject
    typealias Emitter = (JSONObject) -> Void
    typealias ErrorWriter = (String) -> Void

    static func run(_ invocation: Invocation, client: DaemonClient, format: OutputFormat) -> Int32 {
        guard let path = invocation.arguments.first else {
            writeStderr("usage: bt run <script.btl>\n")
            return ExitCode.usage.rawValue
        }
        let statements: [ScriptStatement]
        do {
            statements = try expand(path: path)
        } catch {
            writeStderr("bt: \(error.localizedDescription)\n")
            return ExitCode.usage.rawValue
        }

        return execute(
            statements: statements,
            dry: invocation.global.dry,
            send: { try client.send($0) },
            emit: emitLine,
            writeError: writeStderr
        )
    }

    /// Include expansion happens before execution. Included statements keep the
    /// file path they came from so diagnostics stay honest.
    static func expand(path: String) throws -> [ScriptStatement] {
        try expand(path: path, base: nil, depth: 0, visited: [])
    }

    private static func expand(
        path: String,
        base: String?,
        depth: Int,
        visited: Set<String>
    ) throws -> [ScriptStatement] {
        guard depth < maxIncludeDepth else {
            throw ScriptParseError.malformed(line: 0, message: "@include nested deeper than \(maxIncludeDepth)")
        }
        let resolved: String
        if path.hasPrefix("/") {
            resolved = URL(fileURLWithPath: path).standardizedFileURL.path
        } else {
            let baseURL = base.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
                ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            resolved = baseURL.appendingPathComponent(path).standardizedFileURL.path
        }
        var nextVisited = visited
        guard nextVisited.insert(resolved).inserted else {
            throw ScriptParseError.malformed(line: 0, message: "cyclic @include of \(resolved)")
        }

        let source: String
        do {
            source = try String(contentsOfFile: resolved, encoding: .utf8)
        } catch {
            throw ScriptParseError.malformed(line: 0, message: "could not read \(resolved): \(error.localizedDescription)")
        }
        let parsed = try Script.parse(source)
        var output: [ScriptStatement] = []
        for statement in parsed {
            var tagged = statement
            tagged.source = resolved
            if case .directive(let name, let arguments) = statement.kind,
               name.lowercased() == "include"
            {
                guard let target = arguments.first else {
                    throw ScriptParseError.malformed(line: statement.line, message: "@include needs a path")
                }
                let included = try expand(
                    path: target,
                    base: resolved,
                    depth: depth + 1,
                    visited: nextVisited
                )
                output.append(contentsOf: included)
            } else {
                output.append(tagged)
            }
        }
        return output
    }

    // MARK: - Execution

    private struct FlowFrame {
        var parentActive: Bool
        var active: Bool
        var seenElse: Bool
    }

    private enum FailureMode {
        case stop
        case `continue`
    }

    static func execute(
        statements: [ScriptStatement],
        dry: Bool,
        send: Sender,
        emit: Emitter,
        writeError: ErrorWriter
    ) -> Int32 {
        var variables: [String: String] = [:]
        var namedSessions: [String: String] = [:]
        var nozzle: String?
        var temper: [String] = []
        var session: String?
        var lastResponse: JSONObject?
        var lastOK: Bool?
        var lastVerb: String?
        var lastLine: Int?
        var failureMode: FailureMode = .stop
        var retry: (count: Int, delay: TimeInterval)?
        var frames: [FlowFrame] = []

        func currentActive() -> Bool { frames.last?.active ?? true }

        func output(_ object: JSONObject, line: ScriptStatement, verb: String, redactText: Bool = false) {
            var out = object
            out["line"] = .int(line.line)
            out["verb"] = .string(verb)
            if redactText {
                out["line_text_redacted"] = .bool(true)
            } else {
                out["line_text"] = .string(line.text)
            }
            if let source = line.source { out["source"] = .string(source) }
            emit(out)
        }

        func context() -> ScriptContext {
            ScriptContext(
                variables: variables,
                lastResponse: lastResponse,
                lastOK: lastOK,
                lastVerb: lastVerb,
                lastLine: lastLine
            )
        }

        for statement in statements {
            switch statement.kind {
            case .directive(let rawName, let rawArguments):
                let name = rawName.lowercased()
                let arguments = Script.substitute(rawArguments, variables: variables)

                switch name {
                case "if":
                    let parent = currentActive()
                    let condition = parent && ScriptCondition.evaluate(arguments, context: context())
                    frames.append(FlowFrame(parentActive: parent, active: condition, seenElse: false))
                case "else":
                    guard !frames.isEmpty else {
                        writeError("bt: line \(statement.line): @else without @if\n")
                        return ExitCode.usage.rawValue
                    }
                    guard !frames[frames.count - 1].seenElse else {
                        writeError("bt: line \(statement.line): duplicate @else\n")
                        return ExitCode.usage.rawValue
                    }
                    var frame = frames.removeLast()
                    frame.active = frame.parentActive && !frame.active
                    frame.seenElse = true
                    frames.append(frame)
                case "end":
                    guard !frames.isEmpty else {
                        writeError("bt: line \(statement.line): @end without @if\n")
                        return ExitCode.usage.rawValue
                    }
                    frames.removeLast()
                default:
                    guard currentActive() else { continue }
                    switch name {
                    case "nozzle":
                        nozzle = arguments.first
                    case "temper":
                        temper = arguments
                    case "preheat":
                        if !dry {
                            for target in arguments {
                                let url = normalize(target)
                                _ = try? send(WireRequest(verb: "preheat", arguments: [url]))
                            }
                        }
                    case "set":
                        guard let key = arguments.first else {
                            writeError("bt: line \(statement.line): @set needs a name\n")
                            return ExitCode.usage.rawValue
                        }
                        variables[key] = arguments.dropFirst().joined(separator: " ")
                    case "capture":
                        guard arguments.count >= 2 else {
                            writeError("bt: line \(statement.line): @capture needs a name and field\n")
                            return ExitCode.usage.rawValue
                        }
                        if dry {
                            variables[arguments[0]] = "<captured:\(arguments[1])>"
                            continue
                        }
                        guard let value = Script.capture(lastResponse, field: arguments[1]) else {
                            let out = Wire.failure(
                                .scriptError,
                                message: "no field '\(arguments[1])' in the previous response",
                                hint: "@capture name session"
                            )
                            output(out, line: statement, verb: "capture")
                            return ExitCode.pageFailure.rawValue
                        }
                        variables[arguments[0]] = value
                    case "session":
                        guard let name = arguments.first else {
                            writeError("bt: line \(statement.line): @session needs a name\n")
                            return ExitCode.usage.rawValue
                        }
                        if dry {
                            namedSessions[name] = "<session>"
                            continue
                        }
                        guard let session else {
                            writeError("bt: line \(statement.line): no session yet; run ignite first\n")
                            return ExitCode.usage.rawValue
                        }
                        namedSessions[name] = session
                    case "use":
                        guard let name = arguments.first, let stored = namedSessions[name] else {
                            if dry, let name = arguments.first {
                                namedSessions[name] = "<session>"
                                session = "<session>"
                                continue
                            }
                            writeError("bt: line \(statement.line): unknown named session '\(arguments.first ?? "")\n")
                            return ExitCode.usage.rawValue
                        }
                        session = stored
                    case "retry":
                        guard let raw = arguments.first, let count = Int(raw), count > 0, count <= maxRetries else {
                            writeError("bt: line \(statement.line): @retry needs a count from 1 to \(maxRetries)\n")
                            return ExitCode.usage.rawValue
                        }
                        var delay: TimeInterval = 0.25
                        if let item = arguments.dropFirst().first(where: { $0.hasPrefix("delay=") }),
                           let parsed = ArgumentParser.parseDuration(String(item.dropFirst(6)))
                        {
                            delay = min(10, max(0, parsed))
                        }
                        retry = (count, delay)
                    case "on-failure":
                        let mode = arguments.first?.lowercased() ?? "stop"
                        switch mode {
                        case "continue": failureMode = .continue
                        case "stop": failureMode = .stop
                        default:
                            writeError("bt: line \(statement.line): @on-failure expects continue or stop\n")
                            return ExitCode.usage.rawValue
                        }
                    case "fail":
                        let message = arguments.joined(separator: " ")
                        let out = Wire.failure(
                            .scriptError,
                            message: message.isEmpty ? "@fail stopped the script" : message
                        )
                        output(out, line: statement, verb: "fail")
                        if failureMode == .continue {
                            lastOK = false
                            continue
                        }
                        return ExitCode.pageFailure.rawValue
                    case "include":
                        // Expanded before execution; reaching here is a bug.
                        continue
                    default:
                        writeError("bt: line \(statement.line): unknown directive @\(rawName)\n")
                        return ExitCode.usage.rawValue
                    }
                }

            case .command(let rawTokens):
                guard currentActive() else { continue }
                guard !rawTokens.isEmpty else { continue }
                var argv = Script.substitute(rawTokens, variables: variables)
                let verb = CommandTable.canonical(argv[0])
                argv[0] = verb

                if verb == "assert" {
                    retry = nil
                    let arguments = Array(argv.dropFirst())
                    if dry {
                        emit([
                            "dry": .bool(true),
                            "line": .int(statement.line),
                            "verb": .string("assert"),
                            "args": .array(arguments.map(JSONValue.string)),
                            "source": statement.source.map(JSONValue.string) ?? .null,
                            "line_text": .string(statement.text),
                        ])
                        continue
                    }
                    if let failure = ScriptAssertion.check(arguments, response: lastResponse) {
                        let out = Wire.failure(
                            .assertionFailed,
                            message: failure.message,
                            hint: failure.hint,
                            fields: ["assertion": .string(arguments.joined(separator: " "))]
                        )
                        output(out, line: statement, verb: "assert")
                        lastOK = false
                        lastVerb = "assert"
                        lastLine = statement.line
                        if failureMode == .continue { continue }
                        return ExitCode.pageFailure.rawValue
                    }
                    lastOK = true
                    lastVerb = "assert"
                    lastLine = statement.line
                    output(Wire.success([
                        "assertion": .string(arguments.joined(separator: " ")),
                    ]), line: statement, verb: "assert")
                    continue
                }

                if let nozzle, ["ignite", "thaw", "fetch", "collect"].contains(verb), !argv.contains("--nozzle") {
                    argv += ["--nozzle", nozzle]
                }
                if verb == "ignite", !temper.isEmpty {
                    for token in temper {
                        if token.hasPrefix("rss=") { argv += ["--rss", String(token.dropFirst(4))] }
                        else if token.hasPrefix("cpu=") { argv += ["--cpu", String(token.dropFirst(4))] }
                        else if token.hasPrefix("wall=") { argv += ["--wall", String(token.dropFirst(5))] }
                    }
                }
                if sessionVerbs.contains(verb), !argv.contains("--all") {
                    let id: String
                    if let session {
                        id = session
                    } else if dry {
                        id = "<session>"
                    } else {
                        writeError("bt: line \(statement.line): no session yet; run ignite first\n")
                        return ExitCode.usage.rawValue
                    }
                    argv.insert(id, at: 1)
                }

                let child: Invocation
                do {
                    child = try ArgumentParser.parse(argv)
                } catch let error as ParseError {
                    writeError("bt: line \(statement.line): \(error.message)\n")
                    return ExitCode.usage.rawValue
                } catch {
                    writeError("bt: line \(statement.line): \(error.localizedDescription)\n")
                    return ExitCode.usage.rawValue
                }

                if dry {
                    let sensitive = ["fill", "act", "spark", "storage", "cookies"].contains(verb)
                    var safeArguments = child.arguments
                    if sensitive, safeArguments.count > 2 {
                        safeArguments = Array(safeArguments.prefix(2))
                    }
                    var step: JSONObject = [
                        "dry": .bool(true),
                        "line": .int(statement.line),
                        "verb": .string(verb),
                        "args": .array(safeArguments.map(JSONValue.string)),
                        "source": statement.source.map(JSONValue.string) ?? .null,
                    ]
                    if sensitive {
                        step["line_text_redacted"] = .bool(true)
                        if safeArguments.count < child.arguments.count {
                            step["args_redacted"] = .bool(true)
                        }
                    } else {
                        step["line_text"] = .string(statement.text)
                    }
                    emit(step)
                    continue
                }

                let request: WireRequest
                do {
                    request = try CLI.makeRequest(child, verb: verb, stdoutIsTTY: false)
                } catch let error as ParseError {
                    writeError("bt: line \(statement.line): \(error.message)\n")
                    return ExitCode.usage.rawValue
                } catch {
                    writeError("bt: line \(statement.line): \(error.localizedDescription)\n")
                    return ExitCode.usage.rawValue
                }

                let attempts = retry?.count ?? 1
                let delay = retry?.delay ?? 0
                retry = nil
                var response: JSONObject?
                var transportError: Error?
                var used = 0
                for attempt in 1...attempts {
                    used = attempt
                    do {
                        let value = try send(request)
                        response = value
                        if Wire.isOK(value) || !isRetryable(value) || attempt == attempts { break }
                    } catch {
                        transportError = error
                        if attempt == attempts { break }
                    }
                    if delay > 0 {
                        Thread.sleep(forTimeInterval: delay)
                    }
                }

                if response == nil {
                    let error = transportError
                    var out: JSONObject
                    if let wire = error as? WireError {
                        out = Wire.failure(wire)
                    } else {
                        out = Wire.failure(
                            .daemonUnavailable,
                            message: error?.localizedDescription ?? "the daemon did not answer"
                        )
                    }
                    if used > 1 { out["attempts"] = .int(used) }
                    output(out, line: statement, verb: verb, redactText: true)
                    lastOK = false
                    lastVerb = verb
                    lastLine = statement.line
                    if failureMode == .continue { continue }
                    return (Wire.error(from: out)?.exitCode ?? .daemonUnavailable).rawValue
                }

                let value = response ?? Wire.failure(.internalError, message: "empty response")
                var out = value
                if used > 1 { out["attempts"] = .int(used) }
                let redact = ["fill", "act", "spark", "storage", "cookies"].contains(verb)
                    || value["sensitive"]?.boolValue == true
                output(out, line: statement, verb: verb, redactText: redact)
                lastResponse = value
                lastOK = Wire.isOK(value)
                lastVerb = verb
                lastLine = statement.line

                guard Wire.isOK(value) else {
                    if failureMode == .continue { continue }
                    return (Wire.error(from: value)?.exitCode ?? .pageFailure).rawValue
                }
                if let id = value["session"]?.stringValue {
                    session = id
                }
                if verb == "snuff" {
                    session = nil
                }
                if verb == "collect", let kept = value["pages"]?.arrayValue {
                    // A collect run may leave sessions; remember the first kept
                    // one so a following command has an address.
                    if let first = kept.first(where: { $0["session"]?.stringValue != nil }),
                       let id = first["session"]?.stringValue {
                        session = id
                    }
                }
            }
        }

        if !frames.isEmpty {
            writeError("bt: unclosed @if block\n")
            return ExitCode.usage.rawValue
        }
        return ExitCode.ok.rawValue
    }

    private static func normalize(_ target: String) -> String {
        if target.contains("://") { return target }
        return "https://" + target
    }

    /// Retry only failures another attempt can plausibly fix. A usage error or
    /// an ambiguous locator is not transient.
    private static func isRetryable(_ response: JSONObject) -> Bool {
        guard let code = Wire.error(from: response)?.code else { return false }
        switch code {
        case .timeout, .pageFailure, .daemonBusy, .daemonUnavailable, .internalError:
            return true
        default:
            return false
        }
    }

    private static func emitLine(_ object: JSONObject) {
        guard let line = try? NDJSON.encodeLineString(object) else { return }
        FileHandle.standardOutput.write(Data(line.utf8))
    }

    private static func writeStderr(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}
