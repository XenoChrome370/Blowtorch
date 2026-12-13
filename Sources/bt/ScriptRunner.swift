import BlowtorchProtocol
import Foundation

/// Runs a `.btl` batch script. One command per line, `@directives` set defaults,
/// the first failure stops the run with that command's exit code, and every
/// response is printed as one NDJSON object augmented with `line` and `verb`.
enum ScriptRunner {
    private static let sessionVerbs: Set<String> = [
        "read", "outline", "find", "click", "fill", "select", "press", "upload",
        "wait-for", "back", "forward", "reload", "goto", "look", "spark", "solder",
        "cookies", "storage", "headers", "flicker", "flame", "snuff",
    ]

    static func run(_ invocation: Invocation, client: DaemonClient, format: OutputFormat) -> Int32 {
        guard let path = invocation.arguments.first else {
            writeStderr("usage: bt run <script.btl>\n")
            return ExitCode.usage.rawValue
        }
        let source: String
        do {
            source = try String(contentsOfFile: path, encoding: .utf8)
        } catch {
            writeStderr("bt: could not read \(path): \(error.localizedDescription)\n")
            return ExitCode.usage.rawValue
        }

        let statements: [ScriptStatement]
        do {
            statements = try Script.parse(source)
        } catch {
            writeStderr("bt: \(error.localizedDescription)\n")
            return ExitCode.usage.rawValue
        }

        let dry = invocation.global.dry
        var nozzle: String?
        var temper: [String] = []
        var preheat: [String] = []
        var session: String?

        for statement in statements {
            switch statement.kind {
            case .directive(let name, let arguments):
                switch name.lowercased() {
                case "nozzle":
                    nozzle = arguments.first
                case "temper":
                    temper = arguments
                case "preheat":
                    preheat.append(contentsOf: arguments)
                default:
                    writeStderr("bt: line \(statement.line): unknown directive @\(name)\n")
                    return ExitCode.usage.rawValue
                }
                if name.lowercased() == "preheat", !dry {
                    for target in arguments {
                        let url = normalize(target)
                        _ = try? client.send(WireRequest(verb: "preheat", arguments: [url]))
                    }
                }

            case .command(let tokens):
                guard !tokens.isEmpty else { continue }
                var argv = tokens
                let verb = CommandTable.canonical(argv[0])
                argv[0] = verb

                if let nozzle, ["ignite", "thaw", "fetch"].contains(verb), !argv.contains("--nozzle") {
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
                        writeStderr("bt: line \(statement.line): no session yet; run ignite first\n")
                        return ExitCode.usage.rawValue
                    }
                    argv.insert(id, at: 1)
                }

                let child: Invocation
                do {
                    child = try ArgumentParser.parse(argv)
                } catch let error as ParseError {
                    writeStderr("bt: line \(statement.line): \(error.message)\n")
                    return ExitCode.usage.rawValue
                } catch {
                    writeStderr("bt: line \(statement.line): \(error.localizedDescription)\n")
                    return ExitCode.usage.rawValue
                }

                if dry {
                    let step: JSONObject = [
                        "dry": .bool(true),
                        "line": .int(statement.line),
                        "verb": .string(verb),
                        "args": .array(child.arguments.map(JSONValue.string)),
                    ]
                    emitLine(step)
                    continue
                }

                let request: WireRequest
                do {
                    request = try CLI.makeRequest(child, verb: verb, stdoutIsTTY: false)
                } catch let error as ParseError {
                    writeStderr("bt: line \(statement.line): \(error.message)\n")
                    return ExitCode.usage.rawValue
                } catch {
                    writeStderr("bt: line \(statement.line): \(error.localizedDescription)\n")
                    return ExitCode.usage.rawValue
                }

                let response: JSONObject
                do {
                    response = try client.send(request)
                } catch let error as WireError {
                    var output = Wire.failure(error)
                    output["line"] = .int(statement.line)
                    output["verb"] = .string(verb)
                    emitLine(output)
                    return error.exitCode.rawValue
                } catch {
                    var output = Wire.failure(.daemonUnavailable, message: error.localizedDescription)
                    output["line"] = .int(statement.line)
                    output["verb"] = .string(verb)
                    emitLine(output)
                    return ExitCode.daemonUnavailable.rawValue
                }

                var output = response
                output["line"] = .int(statement.line)
                output["verb"] = .string(verb)
                emitLine(output)

                guard Wire.isOK(response) else {
                    return (Wire.error(from: response)?.exitCode ?? .pageFailure).rawValue
                }
                if let id = response["session"]?.stringValue {
                    session = id
                }
                if verb == "snuff" {
                    session = nil
                }
            }
        }
        return ExitCode.ok.rawValue
    }

    private static func normalize(_ target: String) -> String {
        if target.contains("://") { return target }
        return "https://" + target
    }

    private static func emitLine(_ object: JSONObject) {
        guard let line = try? NDJSON.encodeLineString(object) else { return }
        FileHandle.standardOutput.write(Data(line.utf8))
    }

    private static func writeStderr(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}
