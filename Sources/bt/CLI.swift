import BlowtorchProtocol
import Darwin
import Foundation

/// Thin CLI: parse argv, send one request, print one response. It never links
/// WebKit, which is why it starts in single-digit milliseconds.
public enum CLI {
    public static func run(
        arguments: [String],
        paths: BlowtorchPaths = .standard(),
        stdoutIsTTY: Bool = isatty(STDOUT_FILENO) != 0
    ) -> Int32 {
        let invocation: Invocation
        do {
            invocation = try ArgumentParser.parse(arguments)
        } catch let error as ParseError {
            writeStderr("bt: \(error.message)\n\n" + Help.overview() + "\n")
            return ExitCode.usage.rawValue
        } catch {
            writeStderr("bt: \(error.localizedDescription)\n")
            return ExitCode.internalError.rawValue
        }

        let format = invocation.global.effectiveFormat(stdoutIsTTY: stdoutIsTTY)

        if invocation.versionRequested {
            print("bt \(BlowtorchVersion.current)")
            return ExitCode.ok.rawValue
        }
        if invocation.helpRequested {
            print(Help.text(for: invocation.verb))
            return ExitCode.ok.rawValue
        }

        switch invocation.verb {
        case nil:
            print(Help.overview())
            return ExitCode.usage.rawValue
        case "help":
            if let target = invocation.arguments.first, CommandTable.spec(for: target) == nil {
                writeStderr(Help.text(for: target))
                return ExitCode.usage.rawValue
            }
            print(Help.text(for: invocation.arguments.first))
            return ExitCode.ok.rawValue
        case "completions":
            return completions(invocation)
        default:
            return dispatch(invocation, paths: paths, format: format)
        }
    }

    // MARK: - Commands

    private static func dispatch(
        _ invocation: Invocation,
        paths: BlowtorchPaths,
        format: OutputFormat
    ) -> Int32 {
        guard let verb = invocation.verb, CommandTable.spec(for: verb) != nil else {
            writeStderr("bt: unknown verb '\(invocation.verb ?? "")'\n\n" + Help.overview() + "\n")
            return ExitCode.usage.rawValue
        }

        let defaultTimeout: TimeInterval
        switch verb {
        case "ignite", "goto", "back", "forward", "reload", "read": defaultTimeout = 40
        case "assay", "calibrate", "look", "wait-for": defaultTimeout = 30
        default: defaultTimeout = 8
        }
        let timeout = invocation.global.timeout ?? defaultTimeout
        let client = DaemonClient(paths: paths, timeout: timeout)

        do {
            switch verb {
            case "up":
                return emit(up(client: client), format: format)
            case "down":
                return emit(down(client: client), format: format)
            case "restart":
                _ = down(client: client)
                return emit(up(client: client), format: format)
            case "logs":
                return logs(invocation, paths: paths, format: format)
            case "calibrate":
                return calibrate(client: client, invocation: invocation, format: format)
            default:
                let request = try makeRequest(invocation, verb: verb)
                let response = try client.send(request)
                return emit(response, format: format)
            }
        } catch let error as WireError {
            return emit(Wire.failure(error), format: format)
        } catch let error as ParseError {
            return emit(
                Wire.failure(.badArguments, message: error.message, hint: "bt help \(verb)"),
                format: format
            )
        } catch {
            return emit(
                Wire.failure(.internalError, message: error.localizedDescription),
                format: format
            )
        }
    }

    private static func makeRequest(_ invocation: Invocation, verb: String) throws -> WireRequest {
        var options: JSONObject = [:]

        switch verb {
        case "ignite":
            guard let raw = invocation.arguments.first else {
                throw ParseError.message("ignite needs a URL")
            }
            let timeout = invocation.global.timeout ?? 30
            options["timeout_ms"] = .int(Int(timeout * 1000))
            if invocation.flag("--private") { options["private"] = .bool(true) }
            if invocation.flag("--no-block") { options["block_ads"] = .bool(false) }
            return WireRequest(verb: verb, arguments: [raw], options: options)
        case "snuff":
            options["dry"] = .bool(invocation.global.dry || invocation.flag("--dry"))
            options["yes"] = .bool(invocation.global.yes)
            options["all"] = .bool(invocation.flag("--all"))
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "tune":
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "read", "outline":
            guard let target = invocation.arguments.first else {
                throw ParseError.message("\(verb) needs a session id or URL")
            }
            if let raw = invocation.value("--max") {
                guard let max = Int(raw), max > 0 else {
                    throw ParseError.message("--max must be a positive integer")
                }
                options["max"] = .int(max)
            }
            if let cursor = invocation.value("--cursor") {
                options["cursor"] = .string(cursor)
            }
            if invocation.flag("--refresh") {
                options["refresh"] = .bool(true)
            }
            return WireRequest(verb: verb, arguments: [target], options: options)
        case "find":
            guard invocation.arguments.count >= 2 else {
                throw ParseError.message("find needs a session id and text")
            }
            if invocation.flag("--regex") {
                options["regex"] = .bool(true)
            }
            if let raw = invocation.value("--max") {
                guard let max = Int(raw), max > 0 else {
                    throw ParseError.message("--max must be a positive integer")
                }
                options["max"] = .int(max)
            }
            if let cursor = invocation.value("--cursor") {
                options["cursor"] = .string(cursor)
            }
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "click", "fill", "select", "upload":
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "press":
            if let on = invocation.value("--on") {
                options["on"] = .string(on)
            }
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "wait-for":
            let timeout = invocation.global.timeout ?? 10
            options["timeout_ms"] = .int(Int(timeout * 1000))
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "back", "forward", "reload", "goto":
            guard invocation.arguments.first != nil else {
                throw ParseError.message("\(verb) needs a session id")
            }
            if verb == "goto", invocation.arguments.count < 2 {
                throw ParseError.message("goto needs a session id and URL")
            }
            let timeout = invocation.global.timeout ?? 30
            options["timeout_ms"] = .int(Int(timeout * 1000))
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "look":
            if invocation.flag("--full") {
                options["full"] = .bool(true)
            }
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "damper":
            if let raw = invocation.value("--set") {
                guard let seconds = ArgumentParser.parseDuration(raw) else {
                    throw ParseError.message("--set must look like 900, 15m, or 90s")
                }
                options["seconds"] = .double(seconds)
            }
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "ember":
            options["all"] = .bool(invocation.flag("--all"))
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "preheat":
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        default:
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        }
    }

    private static func completions(_ invocation: Invocation) -> Int32 {
        guard let shell = invocation.arguments.first,
              let script = Completions.script(for: shell)
        else {
            writeStderr("usage: bt completions \(Completions.shells.joined(separator: "|"))\n")
            return ExitCode.usage.rawValue
        }
        print(script)
        return ExitCode.ok.rawValue
    }

    // MARK: - Daemon lifecycle

    private static func up(client: DaemonClient) -> JSONObject {
        do {
            if let ping = try? DaemonLauncher.ping(paths: client.paths, timeout: 0.5) {
                return Wire.success([
                    "started": .bool(false),
                    "pid": ping["pid"] ?? .null,
                    "uptime_seconds": ping["uptime_seconds"] ?? .null,
                    "socket": .string(client.paths.socket.path),
                ])
            }
            let ping = try DaemonLauncher.start(paths: client.paths)
            return Wire.success([
                "started": .bool(true),
                "pid": ping["pid"] ?? .null,
                "socket": .string(client.paths.socket.path),
            ])
        } catch let error as ClientError {
            return Wire.failure(
                .daemonUnavailable,
                message: error.message,
                hint: "inspect \(client.paths.log.path)"
            )
        } catch {
            return Wire.failure(
                .daemonUnavailable,
                message: error.localizedDescription,
                hint: "inspect \(client.paths.log.path)"
            )
        }
    }

    private static func down(client: DaemonClient) -> JSONObject {
        do {
            let response = try client.shutdown()
            if !Wire.isOK(response) { return response }
            // Give the daemon time to remove its socket so `restart` cannot
            // connect to a process that is already exiting.
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline {
                if (try? DaemonLauncher.ping(paths: client.paths, timeout: 0.2)) == nil { break }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return Wire.success([
                "was_running": .bool(true),
                "stopped": .bool(true),
                "socket": .string(client.paths.socket.path),
            ])
        } catch let error as WireError where error.code == .daemonUnavailable {
            return Wire.success([
                "was_running": .bool(false),
                "stopped": .bool(true),
                "socket": .string(client.paths.socket.path),
            ])
        } catch {
            return Wire.failure(.daemonUnavailable, message: error.localizedDescription)
        }
    }

    // MARK: - Logs

    private static func logs(
        _ invocation: Invocation,
        paths: BlowtorchPaths,
        format: OutputFormat
    ) -> Int32 {
        let count = Int(invocation.value("--lines") ?? "") ?? 50
        let existing = readLog(paths: paths, count: max(0, count))

        if !invocation.flag("--follow") {
            if format.isMachine {
                for line in existing {
                    writeMachineLogLine(line)
                }
                return ExitCode.ok.rawValue
            }
            for line in existing { print(line) }
            return ExitCode.ok.rawValue
        }

        for line in existing {
            if format.isMachine {
                writeMachineLogLine(line)
            } else {
                print(line)
            }
        }
        var offset = fileSize(paths.log)
        while true {
            Thread.sleep(forTimeInterval: 0.3)
            let size = fileSize(paths.log)
            guard size > offset else { continue }
            guard let handle = try? FileHandle(forReadingFrom: paths.log) else { continue }
            defer { try? handle.close() }
            try? handle.seek(toOffset: UInt64(offset))
            let data = (try? handle.readToEnd()) ?? Data()
            offset = size
            guard let text = String(data: data, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                if format.isMachine {
                    writeMachineLogLine(String(line))
                } else {
                    print(line)
                }
            }
        }
    }

    private static func readLog(paths: BlowtorchPaths, count: Int) -> [String] {
        guard let text = try? String(contentsOf: paths.log, encoding: .utf8) else { return [] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.isEmpty }
        return Array(lines.suffix(count))
    }

    private static func fileSize(_ url: URL) -> UInt64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber
        else { return 0 }
        return size.uint64Value
    }

    // MARK: - Calibrate

    private static func calibrate(
        client: DaemonClient,
        invocation: Invocation,
        format: OutputFormat
    ) -> Int32 {
        let start = Date()
        do {
            var response = try client.send(WireRequest(verb: "calibrate"))
            let latency = Int((Date().timeIntervalSince(start) * 1000).rounded())
            if var checks = response["checks"]?.arrayValue {
                checks.append(.object([
                    "name": .string("cold_command"),
                    "pass": .bool(latency <= 120),
                    "detail": .string("command round-trip with a warm daemon"),
                    "value": .int(latency),
                    "budget": .int(120),
                ]))
                response["checks"] = .array(checks)
                let pass = checks.allSatisfy { $0["pass"]?.boolValue ?? false }
                response["pass"] = .bool(pass)
                response["measured"] = {
                    var measured = response["measured"]?.objectValue ?? [:]
                    measured["cold_command_ms"] = .int(latency)
                    return .object(measured)
                }()
                if !pass {
                    // A measurement that misses a budget is a temper failure,
                    // but the report is still a successful command.
                    emit(response, format: format)
                    return ExitCode.temperCeiling.rawValue
                }
            }
            return emit(response, format: format)
        } catch let error as WireError {
            return emit(Wire.failure(error), format: format)
        } catch {
            return emit(Wire.failure(.internalError, message: error.localizedDescription), format: format)
        }
    }

    // MARK: - Output

    @discardableResult
    private static func emit(_ response: JSONObject, format: OutputFormat) -> Int32 {
        switch format {
        case .json, .ndjson:
            if let line = try? NDJSON.encodeLineString(response) {
                writeStdout(line)
            } else {
                writeStderr("bt: could not encode response\n")
                return ExitCode.internalError.rawValue
            }
        case .text:
            if Wire.isOK(response), let text = response["text"]?.stringValue {
                writeStdout(text)
            } else {
                writeStdout(human(response))
            }
        case .markdown:
            if Wire.isOK(response), let markdown = response["markdown"]?.stringValue {
                writeStdout(markdown)
            } else {
                writeStdout(human(response))
            }
        case .outline:
            if Wire.isOK(response), let outline = response["outline"]?.arrayValue {
                writeStdout(outline.compactMap(\.stringValue).joined(separator: "\n"))
            } else {
                writeStdout(human(response))
            }
        case .human:
            writeStdout(human(response))
        }

        guard let error = Wire.error(from: response) else {
            return ExitCode.ok.rawValue
        }
        if format.isMachine {
            writeStderr("bt: \(error.message)" + (error.hint.map { " (\($0))" } ?? "") + "\n")
        }
        return error.exitCode.rawValue
    }

    private static func human(_ object: JSONObject) -> String {
        if let error = Wire.error(from: object) {
            var lines = ["error: \(error.message)"]
            if let hint = error.hint { lines.append("hint:  \(hint)") }
            if let checks = object["checks"]?.arrayValue, !checks.isEmpty {
                lines.append("")
                lines.append(contentsOf: renderChecks(checks))
            }
            if object["healthy"]?.boolValue == false, let sessions = object["sessions"]?.objectValue {
                lines.append("sessions: \(sessions["count"]?.intValue ?? 0)")
            }
            return lines.joined(separator: "\n")
        }

        if let matches = object["matches"]?.arrayValue {
            if matches.isEmpty { return "no matches" }
            return matches.compactMap { $0["line"]?.stringValue }.joined(separator: "\n")
        }
        if let markdown = object["markdown"]?.stringValue, !markdown.isEmpty {
            return markdown
        }
        if let outline = object["outline"]?.arrayValue, object["matches"] == nil {
            if outline.isEmpty { return "no outline blocks" }
            return outline.compactMap(\.stringValue).joined(separator: "\n")
        }
        if let result = object["result"]?.stringValue {
            var line = result
            if let block = object["block"]?.stringValue { line += " \(block)" }
            if let session = object["session"]?.stringValue { line += "  session \(session)" }
            if object["navigated"]?.boolValue == true, let url = object["url"]?.stringValue {
                line += "  -> \(url)"
            }
            return line
        }
        if let block = object["block"]?.stringValue, object["session"] != nil {
            return "\(block)  \(object["text"]?.stringValue ?? "")"
        }
        if let path = object["path"]?.stringValue, let bytes = object["bytes"]?.intValue {
            let width = object["width"]?.intValue ?? 0
            let height = object["height"]?.intValue ?? 0
            return "\(path)  \(formatBytes(bytes))  \(width)x\(height)"
        }
        if let entries = object["entries"]?.arrayValue {
            if entries.isEmpty { return "ember cache is empty" }
            var lines = ["URL  BLOCKS  BYTES  AGE"]
            for item in entries {
                guard let entry = item.objectValue else { continue }
                lines.append(
                    "\(entry["url"]?.stringValue ?? "")  "
                        + "\(entry["blocks"]?.intValue ?? 0)  "
                        + "\(formatBytes(entry["bytes"]?.intValue ?? 0))  "
                        + formatSeconds(entry["age_seconds"]?.doubleValue ?? 0)
                )
            }
            lines.append("\(entries.count) entry(s), \(formatBytes(object["bytes"]?.intValue ?? 0)) / \(formatBytes(object["max_bytes"]?.intValue ?? 0))")
            return lines.joined(separator: "\n")
        }
        if let window = object["damper_seconds"]?.doubleValue {
            var lines: [String] = []
            if object["applied"]?.boolValue == true {
                lines.append("damper set to \(formatSeconds(window))")
            }
            lines.append("damper \(formatSeconds(window))  idle \(formatSeconds(object["idle_seconds"]?.doubleValue ?? 0))  fires in \(formatSeconds(object["fires_in_seconds"]?.doubleValue ?? 0))")
            lines.append("  memory floor \(formatBytes(object["memory_floor_bytes"]?.intValue ?? 0))  idle rss \(formatBytes(object["idle_rss_bytes"]?.intValue ?? 0))")
            lines.append("  \(object["session_count"]?.intValue ?? 0) session(s) would drop; \(object["ember_entries"]?.intValue ?? 0) ember entries retained")
            return lines.joined(separator: "\n")
        }
        if let dropped = object["dropped"]?.intValue {
            return "dropped \(dropped) ember entr\(dropped == 1 ? "y" : "ies")"
        }
        if let checks = object["checks"]?.arrayValue {
            var lines = ["\(object["pass"]?.boolValue == true ? "PASS" : "FAIL")  constraint table"]
            lines.append(contentsOf: renderChecks(checks))
            return lines.joined(separator: "\n")
        }
        if let sessions = object["sessions"]?.arrayValue {
            if sessions.isEmpty { return "no sessions" }
            var lines = ["ID    AGE     LAST    RSS      TITLE — URL"]
            for item in sessions {
                guard let session = item.objectValue else { continue }
                let id = session["id"]?.stringValue ?? "?"
                let age = formatSeconds(session["age_seconds"]?.doubleValue ?? 0)
                let last = formatSeconds(session["last_action_seconds_ago"]?.doubleValue ?? 0)
                let rss = formatBytes(session["rss_bytes"]?.intValue ?? 0)
                let url = session["url"]?.stringValue ?? ""
                let title = session["title"]?.stringValue ?? ""
                let display = title.isEmpty ? url : "\(title) — \(url)"
                lines.append(
                    "\(id.padding(toLength: 5, withPad: " ", startingAt: 0)) "
                        + "\(age.padding(toLength: 7, withPad: " ", startingAt: 0)) "
                        + "\(last.padding(toLength: 7, withPad: " ", startingAt: 0)) "
                        + "\(rss.padding(toLength: 8, withPad: " ", startingAt: 0)) "
                        + display
                )
            }
            return lines.joined(separator: "\n")
        }
        if let health = object["healthy"]?.boolValue {
            var lines = ["daemon \(health ? "healthy" : "unhealthy")"]
            if let daemon = object["daemon"]?.objectValue {
                let uptime = formatSeconds(daemon["uptime_seconds"]?.doubleValue ?? 0)
                lines.append("  pid \(daemon["pid"]?.intValue ?? 0)  uptime \(uptime)  rss \(formatBytes(daemon["rss_bytes"]?.intValue ?? 0))")
            }
            if let socket = object["socket"]?.objectValue {
                lines.append("  socket \(socket["path"]?.stringValue ?? "")  mode \(socket["permissions"]?.stringValue ?? "?")")
            }
            if let engine = object["engine"]?.objectValue {
                lines.append("  engine \(engine["webkit"]?.stringValue ?? "unknown")")
            }
            if let blocklist = object["blocklist"]?.objectValue {
                lines.append("  blocklist \(blocklist["state"]?.stringValue ?? "unknown")")
            }
            if let checks = object["checks"]?.arrayValue {
                lines.append("")
                lines.append(contentsOf: renderChecks(checks))
            }
            return lines.joined(separator: "\n")
        }
        if object["ok"]?.boolValue == true, let session = object["session"]?.stringValue {
            var lines: [String] = []
            if let url = object["url"]?.stringValue {
                let status = object["status"]?.intValue.map(String.init) ?? "?"
                lines.append("\(session)  \(status)  \(url)")
                if let title = object["title"]?.stringValue, !title.isEmpty {
                    lines.append("  \(title)")
                }
                if let timing = object["timing"]?.objectValue {
                    lines.append("  text \(timing["text_ms"]?.intValue ?? 0) ms, ttfb \(timing["ttfb_ms"]?.intValue ?? 0) ms")
                }
            } else {
                lines.append("session \(session)")
                if let before = object["rss_before"]?.intValue, let after = object["rss_after"]?.intValue {
                    lines.append("  rss \(formatBytes(before)) -> \(formatBytes(after)), \(object["pages_surviving"]?.intValue ?? 0) surviving")
                }
            }
            return lines.joined(separator: "\n")
        }
        if object["ok"]?.boolValue == true, object["snuffed"]?.arrayValue != nil {
            let ids = object["snuffed"]?.arrayValue?.compactMap(\.stringValue) ?? []
            return "snuffed \(ids.count) session(s): \(ids.joined(separator: " "))"
        }
        if object["ok"]?.boolValue == true, let pid = object["pid"]?.intValue {
            let uptime = formatSeconds(object["uptime_seconds"]?.doubleValue ?? 0)
            return "blowtorchd pid \(pid), uptime \(uptime)"
        }

        return prettyJSON(object)
    }

    private static func renderChecks(_ checks: [JSONValue]) -> [String] {
        checks.compactMap { value in
            guard let check = value.objectValue else { return nil }
            let pass = check["pass"]?.boolValue == true
            let name = check["name"]?.stringValue ?? "?"
            let detail = check["detail"]?.stringValue ?? ""
            let label = name.count >= 16 ? name + " " : name.padding(toLength: 16, withPad: " ", startingAt: 0)
            var line = "  [\(pass ? "PASS" : "FAIL")] \(label) \(detail)"
            if let value = check["value"]?.intValue {
                line += " (\(formatMetric(name: name, value: value)))"
                if let budget = check["budget"]?.intValue {
                    line += " budget \(formatMetric(name: name, value: budget))"
                }
            }
            return line
        }
    }

    private static func formatMetric(name: String, value: Int) -> String {
        if name.hasSuffix("_ms") || name == "cold_command" { return "\(value) ms" }
        if name.contains("rss") || name.contains("bytes") || name == "resident_binary" {
            return formatBytes(value)
        }
        return "\(value)"
    }

    private static func formatSeconds(_ seconds: Double) -> String {
        if seconds < 60 { return "\(Int(seconds))s" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        return "\(Int(seconds / 3600))h"
    }

    private static func formatBytes(_ bytes: Int) -> String {
        let mb = Double(bytes) / (1024 * 1024)
        if mb >= 1 { return String(format: "%.1f MB", mb) }
        let kb = Double(bytes) / 1024
        return String(format: "%.0f KB", kb)
    }

    private static func prettyJSON(_ object: JSONObject) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(JSONValue.object(object)),
              let text = String(data: data, encoding: .utf8)
        else { return "{}" }
        return text
    }

    private static func writeMachineLogLine(_ line: String) {
        guard let encoded = try? NDJSON.encodeLineString(["ok": .bool(true), "line": .string(line)]) else {
            return
        }
        writeStdout(encoded)
    }

    private static func writeStdout(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
        if !text.hasSuffix("\n") {
            FileHandle.standardOutput.write(Data([0x0A]))
        }
    }

    private static func writeStderr(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}
