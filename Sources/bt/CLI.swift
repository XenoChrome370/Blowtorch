import BlowtorchClient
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

        var normalized = invocation
        if let verb = normalized.verb {
            normalized.verb = CommandTable.canonical(verb)
        }
        let format = normalized.global.effectiveFormat(stdoutIsTTY: stdoutIsTTY)

        if normalized.versionRequested {
            print("bt \(BlowtorchVersion.current)")
            return ExitCode.ok.rawValue
        }
        if normalized.helpRequested {
            print(Help.text(for: normalized.verb))
            return ExitCode.ok.rawValue
        }

        switch normalized.verb {
        case nil:
            print(Help.overview())
            return ExitCode.usage.rawValue
        case "help":
            if let target = normalized.arguments.first, CommandTable.spec(for: target) == nil {
                writeStderr(Help.text(for: target))
                return ExitCode.usage.rawValue
            }
            print(Help.text(for: normalized.arguments.first))
            return ExitCode.ok.rawValue
        case "completions":
            return completions(normalized)
        default:
            return dispatch(normalized, paths: paths, format: format, stdoutIsTTY: stdoutIsTTY)
        }
    }

    // MARK: - Commands

    private static func dispatch(
        _ invocation: Invocation,
        paths: BlowtorchPaths,
        format: OutputFormat,
        stdoutIsTTY: Bool
    ) -> Int32 {
        guard let verb = invocation.verb, CommandTable.spec(for: verb) != nil else {
            writeStderr("bt: unknown verb '\(invocation.verb ?? "")'\n\n" + Help.overview() + "\n")
            return ExitCode.usage.rawValue
        }

        let timeout = clientTimeout(for: invocation, verb: verb)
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
            case "ash":
                return ash(invocation, client: client, paths: paths, format: format)
            case "watch":
                if hasMonitorCondition(invocation) {
                    let request = try makeRequest(invocation, verb: "monitor", stdoutIsTTY: stdoutIsTTY)
                    return emit(try client.send(request), format: format)
                }
                return Watch.run(invocation, client: client, format: format)
            case "run":
                return ScriptRunner.run(invocation, client: client, format: format)
            case "mcp":
                return MCP.run(paths: paths)
            default:
                let request = try makeRequest(invocation, verb: verb, stdoutIsTTY: stdoutIsTTY)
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

    /// Verbs whose `--timeout` is forwarded to the daemon as an in-page
    /// deadline. The client deadline must outlive it, or the user sees a client
    /// timeout for a navigation that is still running.
    static let forwardedDeadlineVerbs: Set<String> = [
        "ignite", "read", "wait-for", "back", "forward", "reload", "goto", "spark", "flicker", "fetch",
        "monitor", "watch", "collect",
    ]

    static func defaultClientTimeout(for verb: String) -> TimeInterval {
        switch verb {
        case "ignite", "goto", "back", "forward", "reload", "read", "outline", "find", "act": return 40
        case "assay", "calibrate", "look", "wait-for", "flicker", "flame", "monitor", "watch": return 30
        case "solder": return 120
        case "collect": return 900
        case "fume", "nozzle", "export-nozzle", "import-nozzle", "quench", "thaw", "ash", "gauge": return 30
        case "fetch": return 60
        case "cookies", "storage", "headers", "spark", "eval": return 10
        case "locate", "forms", "diagnose", "approvals", "memory": return 30
        default: return 8
        }
    }

    /// The daemon-side deadline for verbs that forward `--timeout`, matching
    /// the defaults `makeRequest` applies.
    static func forwardedDeadline(for invocation: Invocation, verb: String) -> TimeInterval? {
        guard forwardedDeadlineVerbs.contains(verb) else { return nil }
        switch verb {
        case "wait-for": return invocation.global.timeout ?? 10
        case "spark", "eval": return invocation.global.timeout ?? 0.25
        case "fetch": return invocation.global.timeout ?? 60
        case "monitor", "watch": return invocation.global.timeout ?? 30
        case "collect": return invocation.global.timeout ?? 30
        default: return invocation.global.timeout ?? 30
        }
    }

    /// `ignite` and other navigation verbs use `--timeout` as the in-page
    /// deadline. Keep the socket deadline strictly larger so a timed-out page
    /// is reported as a navigation timeout with the navigation remedy.
    static func clientTimeout(for invocation: Invocation, verb: String) -> TimeInterval {
        let fallback = defaultClientTimeout(for: verb)
        guard let deadline = forwardedDeadline(for: invocation, verb: verb) else {
            return invocation.global.timeout ?? fallback
        }
        return max(fallback, deadline + 5)
    }

    static func makeRequest(
        _ invocation: Invocation,
        verb: String,
        stdoutIsTTY: Bool
    ) throws -> WireRequest {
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
            if let nozzle = invocation.value("--nozzle") { options["nozzle"] = .string(nozzle) }
            if invocation.flag("--blue") { options["blue"] = .bool(true) }
            if let raw = invocation.value("--rss") {
                guard let bytes = ArgumentParser.parseByteSize(raw) else {
                    throw ParseError.message("--rss must look like 64mb or 67108864")
                }
                options["rss_bytes"] = .int(bytes)
            }
            if let raw = invocation.value("--cpu") {
                guard let percent = ArgumentParser.parsePercent(raw) else {
                    throw ParseError.message("--cpu must look like 10% or 25")
                }
                options["cpu_percent"] = .double(percent)
            }
            if let raw = invocation.value("--wall") {
                guard let seconds = ArgumentParser.parseDuration(raw) else {
                    throw ParseError.message("--wall must look like 8s")
                }
                options["wall_seconds"] = .double(seconds)
            }
            let blocks = invocation.repeated("--block")
            if !blocks.isEmpty { options["block"] = .array(blocks.map(JSONValue.string)) }
            let mocks = invocation.repeated("--mock").compactMap { raw -> JSONValue? in
                guard let equals = raw.firstIndex(of: "=") else { return nil }
                let pattern = String(raw[..<equals]).trimmingCharacters(in: .whitespaces)
                let path = String(raw[raw.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
                guard !pattern.isEmpty, !path.isEmpty else { return nil }
                return .object(["pattern": .string(pattern), "path": .string(path)])
            }
            if !mocks.isEmpty { options["mocks"] = .array(mocks) }
            var headerMap: JSONObject = [:]
            for raw in invocation.repeated("--header") {
                if let colon = raw.firstIndex(of: ":") {
                    let name = String(raw[..<colon]).trimmingCharacters(in: .whitespaces)
                    let value = String(raw[raw.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty { headerMap[name] = .string(value) }
                }
            }
            if !headerMap.isEmpty { options["headers"] = .object(headerMap) }
            if invocation.flag("--ignore-robots") { options["ignore_robots"] = .bool(true) }
            let allow = invocation.repeated("--allow-download")
            if !allow.isEmpty { options["allow_download"] = .array(allow.map(JSONValue.string)) }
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
            if let nozzle = invocation.value("--nozzle") { options["nozzle"] = .string(nozzle) }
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
            if let grep = invocation.value("--grep") {
                options["grep"] = .string(grep)
            }
            if verb == "read" {
                options["timeout_ms"] = .int(Int((invocation.global.timeout ?? 30) * 1000))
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
            applyApprovalOptions(invocation, to: &options)
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "press":
            if let on = invocation.value("--on") {
                options["on"] = .string(on)
            }
            applyApprovalOptions(invocation, to: &options)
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
        case "spark":
            guard invocation.arguments.count >= 2 else {
                throw ParseError.message("spark needs a session id and an expression")
            }
            let timeout = invocation.global.timeout ?? 0.25
            options["timeout_ms"] = .int(Int(timeout * 1000))
            if invocation.flag("--allow-net") { options["allow_net"] = .bool(true) }
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "solder":
            guard invocation.arguments.first != nil else {
                throw ParseError.message("solder needs a session id")
            }
            if let to = invocation.value("--to") { options["to"] = .string(to) }
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "fume":
            for (flag, key) in [
                ("--cookies", "cookies"), ("--storage", "storage"),
                ("--cache", "cache"), ("--ember", "ember"),
            ] where invocation.flag(flag) {
                options[key] = .bool(true)
            }
            if invocation.flag("--profile") { options["profile"] = .bool(true) }
            options["dry"] = .bool(invocation.global.dry || invocation.flag("--dry"))
            options["yes"] = .bool(invocation.global.yes)
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "nozzle":
            if invocation.flag("--blue") { options["blue"] = .bool(true) }
            if let ua = invocation.value("--user-agent") { options["user_agent"] = .string(ua) }
            if let proxy = invocation.value("--proxy") { options["proxy"] = .string(proxy) }
            if let header = invocation.value("--header") { options["header"] = .string(header) }
            options["yes"] = .bool(invocation.global.yes)
            options["dry"] = .bool(invocation.global.dry || invocation.flag("--dry"))
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "export-nozzle":
            guard invocation.arguments.first != nil else {
                throw ParseError.message("export-nozzle needs a nozzle name")
            }
            guard let to = invocation.value("--to") else {
                throw ParseError.message("export-nozzle needs --to <path>")
            }
            options["to"] = .string(to)
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "import-nozzle":
            guard invocation.arguments.first != nil else {
                throw ParseError.message("import-nozzle needs an archive path")
            }
            if let name = invocation.value("--as") { options["as"] = .string(name) }
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "cookies":
            if let domain = invocation.value("--domain") { options["domain"] = .string(domain) }
            if let path = invocation.value("--path") { options["path"] = .string(path) }
            if invocation.flag("--secure") { options["secure"] = .bool(true) }
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "storage":
            if let area = invocation.value("--area") { options["area"] = .string(area) }
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "headers":
            let requested = invocation.flag("--reveal")
            let allowed = requested && (invocation.global.yes || stdoutIsTTY)
            options["reveal"] = .bool(allowed)
            options["reveal_requested"] = .bool(requested)
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "flicker":
            guard invocation.arguments.first != nil else {
                throw ParseError.message("flicker needs a session id")
            }
            if let since = invocation.value("--since") { options["since"] = .string(since) }
            options["timeout_ms"] = .int(Int((invocation.global.timeout ?? 30) * 1000))
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "fetch":
            guard invocation.arguments.first != nil else {
                throw ParseError.message("fetch needs a URL")
            }
            guard let to = invocation.value("--to") else {
                throw ParseError.message("fetch needs --to <path>")
            }
            options["to"] = .string(to)
            if invocation.flag("--force") { options["force"] = .bool(true) }
            if let nozzle = invocation.value("--nozzle") { options["nozzle"] = .string(nozzle) }
            options["timeout_ms"] = .int(Int((invocation.global.timeout ?? 60) * 1000))
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "flame":
            if invocation.flag("--recheck") { options["recheck"] = .bool(true) }
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "quench":
            options["yes"] = .bool(invocation.global.yes)
            options["dry"] = .bool(invocation.global.dry || invocation.flag("--dry"))
            if let name = invocation.value("--as") { options["as"] = .string(name) }
            if invocation.flag("--keep") { options["keep"] = .bool(true) }
            var arguments = invocation.arguments
            if invocation.flag("--drop") {
                if let name = arguments.first {
                    arguments = ["drop", name]
                } else {
                    throw ParseError.message("quench --drop needs a name")
                }
            }
            return WireRequest(verb: verb, arguments: arguments, options: options)
        case "thaw":
            guard invocation.arguments.first != nil else {
                throw ParseError.message("thaw needs a quench name")
            }
            if let nozzle = invocation.value("--nozzle") { options["nozzle"] = .string(nozzle) }
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "locate":
            guard invocation.arguments.first != nil else {
                throw ParseError.message("locate needs a session id")
            }
            applySemanticOptions(invocation, to: &options)
            if invocation.flag("--memory") { options["memory"] = .bool(true) }
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "act":
            guard invocation.arguments.first != nil else {
                throw ParseError.message("act needs a session id")
            }
            applySemanticOptions(invocation, to: &options)
            if let action = invocation.value("--action") { options["action"] = .string(action) }
            if let value = invocation.value("--value") { options["value"] = .string(value) }
            if let key = invocation.value("--key") { options["key"] = .string(key) }
            let files = invocation.repeated("--file")
            if !files.isEmpty { options["files"] = .array(files.map(JSONValue.string)) }
            if invocation.flag("--memory") { options["memory"] = .bool(true) }
            if invocation.flag("--learn") { options["learn"] = .bool(true) }
            applyApprovalOptions(invocation, to: &options)
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "forms":
            guard invocation.arguments.first != nil else {
                throw ParseError.message("forms needs a session id")
            }
            if let form = invocation.value("--form") { options["form"] = .string(form) }
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "monitor", "watch":
            guard invocation.arguments.first != nil else {
                throw ParseError.message("\(verb) needs a session id")
            }
            applyMonitorOptions(invocation, to: &options)
            options["timeout_ms"] = .int(Int((invocation.global.timeout ?? 30) * 1000))
            return WireRequest(verb: "monitor", arguments: [invocation.arguments[0]], options: options)
        case "collect":
            var urls = invocation.arguments
            if let from = invocation.value("--from") {
                guard let text = try? String(contentsOfFile: from, encoding: .utf8) else {
                    throw ParseError.message("could not read --from \(from)")
                }
                urls += text
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            }
            guard !urls.isEmpty else {
                throw ParseError.message("collect needs at least one URL")
            }
            if let raw = invocation.value("--concurrency") {
                guard let value = Int(raw), value > 0 else {
                    throw ParseError.message("--concurrency must be a positive integer")
                }
                options["concurrency"] = .int(value)
            }
            if let raw = invocation.value("--max-blocks") {
                guard let value = Int(raw), value > 0 else {
                    throw ParseError.message("--max-blocks must be a positive integer")
                }
                options["max_blocks"] = .int(value)
            }
            if let raw = invocation.value("--max-chars") {
                guard let value = Int(raw), value > 0 else {
                    throw ParseError.message("--max-chars must be a positive integer")
                }
                options["max_chars"] = .int(value)
            }
            if invocation.flag("--keep") { options["keep"] = .bool(true) }
            if let nozzle = invocation.value("--nozzle") { options["nozzle"] = .string(nozzle) }
            if invocation.flag("--ignore-robots") { options["ignore_robots"] = .bool(true) }
            options["timeout_ms"] = .int(Int((invocation.global.timeout ?? 30) * 1000))
            return WireRequest(verb: verb, arguments: urls, options: options)
        case "diagnose":
            guard invocation.arguments.first != nil else {
                throw ParseError.message("diagnose needs a session id")
            }
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        case "approvals", "approval":
            options["all"] = .bool(invocation.flag("--all"))
            if let status = invocation.value("--status") { options["status"] = .string(status) }
            if let note = invocation.value("--note") { options["note"] = .string(note) }
            options["yes"] = .bool(invocation.global.yes)
            return WireRequest(verb: "approvals", arguments: invocation.arguments, options: options)
        case "memory":
            if let host = invocation.value("--domain") { options["domain"] = .string(host) }
            if let key = invocation.value("--key") { options["key"] = .string(key) }
            options["all"] = .bool(invocation.flag("--all"))
            options["yes"] = .bool(invocation.global.yes)
            options["dry"] = .bool(invocation.global.dry || invocation.flag("--dry"))
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        default:
            return WireRequest(verb: verb, arguments: invocation.arguments, options: options)
        }
    }

    private static func applyApprovalOptions(_ invocation: Invocation, to options: inout JSONObject) {
        if let approval = invocation.value("--approval") { options["approval_id"] = .string(approval) }
        if invocation.flag("--require-approval") { options["require_approval"] = .bool(true) }
        if let reason = invocation.value("--reason") { options["approval_reason"] = .string(reason) }
    }

    private static func applySemanticOptions(_ invocation: Invocation, to options: inout JSONObject) {
        for key in ["role", "name", "text", "href"] {
            if let value = invocation.value("--" + key) { options[key] = .string(value) }
        }
        if invocation.flag("--fuzzy") { options["fuzzy"] = .bool(true) }
        if let raw = invocation.value("--max") {
            if let value = Int(raw), value > 0 { options["max"] = .int(value) }
        }
        if let raw = invocation.value("--nth") {
            if let value = Int(raw), value >= 0 { options["nth"] = .int(value) }
        }
    }

    private static func applyMonitorOptions(_ invocation: Invocation, to options: inout JSONObject) {
        for key in ["until-text", "until-gone", "until-changed", "until-url", "until-title"] {
            if let value = invocation.value("--" + key) {
                options[key.replacingOccurrences(of: "-", with: "_")] = .string(value)
            }
        }
        if invocation.flag("--until-any-change") { options["until_any_change"] = .bool(true) }
        if let raw = invocation.value("--poll") {
            if let seconds = ArgumentParser.parseDuration(raw) {
                options["poll_ms"] = .int(Int(seconds * 1000))
            }
        }
        if let raw = invocation.value("--max-polls"), let value = Int(raw), value > 0 {
            options["max_polls"] = .int(value)
        }
    }

    static func hasMonitorCondition(_ invocation: Invocation) -> Bool {
        if invocation.flag("--until-any-change") { return true }
        return ["--until-text", "--until-gone", "--until-changed", "--until-url", "--until-title"]
            .contains { invocation.value($0) != nil }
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
                    "detail": .string("command round-trip; includes daemon startup if absent"),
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

    // MARK: - Ash

    private static func ash(
        _ invocation: Invocation,
        client: DaemonClient,
        paths: BlowtorchPaths,
        format: OutputFormat
    ) -> Int32 {
        let action = invocation.arguments.first ?? "tail"
        switch action {
        case "replay":
            do {
                var options: JSONObject = [:]
                options["dry"] = .bool(invocation.global.dry || invocation.flag("--dry"))
                if let nozzle = invocation.value("--nozzle") { options["nozzle"] = .string(nozzle) }
                let request = WireRequest(verb: "ash", arguments: invocation.arguments, options: options)
                return emit(try client.send(request), format: format)
            } catch let error as WireError {
                return emit(Wire.failure(error), format: format)
            } catch {
                return emit(Wire.failure(.internalError, message: error.localizedDescription), format: format)
            }
        case "stats":
            let events = AshReader.events(in: paths.ashLog, session: invocation.value("--session"))
            return emit(
                Wire.success([
                    "stats": .object(AshReader.stats(events).jsonObject),
                    "path": .string(paths.ashLog.path),
                ]),
                format: format
            )
        default:
            let count = Int(invocation.value("--lines") ?? "") ?? 50
            let session = invocation.value("--session")
            let existing = readAsh(paths: paths, count: max(0, count), session: session)
            outputAsh(existing, format: format)
            guard invocation.flag("--follow") else {
                return ExitCode.ok.rawValue
            }
            var offset = fileSize(paths.ashLog)
            while true {
                Thread.sleep(forTimeInterval: 0.3)
                let size = fileSize(paths.ashLog)
                guard size > offset else { continue }
                guard let handle = try? FileHandle(forReadingFrom: paths.ashLog) else { continue }
                defer { try? handle.close() }
                try? handle.seek(toOffset: UInt64(offset))
                let data = (try? handle.readToEnd()) ?? Data()
                offset = size
                guard let text = String(data: data, encoding: .utf8) else { continue }
                let fresh = text
                    .split(separator: "\n", omittingEmptySubsequences: true)
                    .compactMap { try? NDJSON.decodeLine(String($0)) }
                    .filter { session == nil || $0["session"]?.stringValue == session }
                outputAsh(fresh, format: format)
            }
        }
    }

    private static func readAsh(paths: BlowtorchPaths, count: Int, session: String?) -> [JSONObject] {
        guard let text = try? String(contentsOf: paths.ashLog, encoding: .utf8) else { return [] }
        let events = text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { try? NDJSON.decodeLine(String($0)) }
            .filter { session == nil || $0["session"]?.stringValue == session }
        return Array(events.suffix(count))
    }

    private static func outputAsh(_ events: [JSONObject], format: OutputFormat) {
        if format.isMachine {
            for event in events {
                if let line = try? NDJSON.encodeLineString(event) {
                    writeStdout(line)
                }
            }
            return
        }
        for event in events {
            var parts: [String] = [event["ts"]?.stringValue ?? "", event["event"]?.stringValue ?? "?"]
            for key in ["session", "verb", "url", "status", "added", "removed", "bytes"] {
                guard let value = event[key] else { continue }
                switch value {
                case .string(let text): parts.append(text)
                case .int(let number): parts.append(String(number))
                default: break
                }
            }
            writeStdout(parts.joined(separator: " "))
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
            if let approval = object["approval"]?.objectValue {
                lines.append("approval \(approval["id"]?.stringValue ?? "?"): \(approval["status"]?.stringValue ?? "pending")")
                if let target = approval["target"]?.stringValue { lines.append("  target: \(target)") }
                if let seconds = approval["expires_in_seconds"]?.doubleValue {
                    lines.append("  expires in \(formatSeconds(seconds))")
                }
            }
            if let condition = object["condition"]?.objectValue,
               let kind = condition["kind"]?.stringValue {
                lines.append("condition: \(kind) \(condition["value"]?.stringValue ?? condition["block"]?.stringValue ?? "")")
                lines.append("  polls \(object["polls"]?.intValue ?? 0), \(object["elapsed_ms"]?.intValue ?? 0) ms")
            }
            if let candidates = object["matches"]?.arrayValue, !candidates.isEmpty {
                lines.append("candidates:")
                lines.append(contentsOf: candidates.compactMap { $0["line"]?.stringValue }.prefix(10))
            }
            if let failures = object["failures"]?.arrayValue, !failures.isEmpty {
                lines.append("failed pages:")
                for value in failures.prefix(10) {
                    guard let page = value.objectValue else { continue }
                    lines.append("  \(page["url"]?.stringValue ?? "")  \(page["error_message"]?.stringValue ?? "")")
                }
            }
            if let near = object["near_misses"]?.arrayValue, !near.isEmpty {
                lines.append("near misses (not actionable):")
                lines.append(contentsOf: near.compactMap { $0["line"]?.stringValue }.prefix(5))
            }
            if let checks = object["checks"]?.arrayValue, !checks.isEmpty {
                lines.append("")
                lines.append(contentsOf: renderChecks(checks))
            }
            if object["healthy"]?.boolValue == false, let sessions = object["sessions"]?.objectValue {
                lines.append("sessions: \(sessions["count"]?.intValue ?? 0)")
            }
            return lines.joined(separator: "\n")
        }

        if object["form_count"] != nil, object["forms"]?.arrayValue != nil {
            return renderForms(object)
        }
        if object["result_count"] != nil, object["pages"]?.arrayValue != nil {
            return renderCollect(object)
        }
        if object["dom"]?.objectValue != nil, object["navigation"]?.objectValue != nil {
            return renderDiagnose(object)
        }
        if object["met"]?.boolValue != nil, object["condition"] != nil {
            return renderMonitor(object)
        }
        if object["pending"]?.intValue != nil, object["approvals"]?.arrayValue != nil {
            return renderApprovals(object)
        }
        if object["domain_count"] != nil, object["domains"]?.arrayValue != nil {
            return renderMemoryList(object)
        }
        if object["domain"]?.objectValue != nil, object["entries"]?.arrayValue != nil {
            return renderMemoryShow(object)
        }

        if let stats = object["stats"]?.objectValue {
            return "events \(stats["events"]?.intValue ?? 0), navigations \(stats["navigations"]?.intValue ?? 0), requests \(stats["requests"]?.intValue ?? 0), sparks \(stats["sparks"]?.intValue ?? 0), blocked \(stats["blocked"]?.intValue ?? 0), \(formatBytes(stats["bytes"]?.intValue ?? 0))"
        }
        if object["changed"]?.boolValue == false {
            return "no changes"
        }
        if object["changed"] != nil, let diff = object["diff_text"]?.stringValue {
            return diff.isEmpty ? "no changes" : diff
        }
        if let quenched = object["quenched"]?.arrayValue {
            if quenched.isEmpty { return "no quenched sessions" }
            var lines = ["NAME  AGE  CONTROLS  URL"]
            for item in quenched {
                guard let entry = item.objectValue else { continue }
                lines.append(
                    "\(entry["name"]?.stringValue ?? "?")  "
                        + "\(formatSeconds(entry["age_seconds"]?.doubleValue ?? 0))  "
                        + "\(entry["history"]?.intValue ?? 0)  "
                        + "\(entry["url"]?.stringValue ?? "")"
                )
            }
            return lines.joined(separator: "\n")
        }
        if let name = object["name"]?.stringValue,
           object["controls"]?.intValue != nil,
           object["kept"]?.boolValue != nil {
            let kept = object["kept"]?.boolValue == true ? "kept running" : "session frozen"
            return "quenched \(name)  \(object["controls"]?.intValue ?? 0) control(s), \(object["history"]?.intValue ?? 0) history  \(kept)"
        }
        if let queue = object["queue"]?.objectValue, object["temper"] != nil {
            var lines = ["sessions \(object["session_count"]?.intValue ?? 0), queue \(queue["active"]?.intValue ?? 0)/\(queue["limit"]?.intValue ?? 0) active, depth \(queue["depth"]?.intValue ?? 0)"]
            lines.append("  rss \(formatBytes(object["rss_bytes"]?.intValue ?? 0)), ember \(object["ember_entries"]?.intValue ?? 0) entr(ies) \(formatBytes(object["ember_bytes"]?.intValue ?? 0))")
            if let defaults = object["temper"]?["defaults"]?.objectValue {
                lines.append("  temper defaults rss \(formatBytes(defaults["rss_bytes"]?.intValue ?? 0)), cpu \(Int(defaults["cpu_percent"]?.doubleValue ?? 0))%, wall \(Int(defaults["wall_seconds"]?.doubleValue ?? 0))s")
            }
            if let would = object["temper"]?["would_refuse"]?.arrayValue, !would.isEmpty {
                lines.append("  would refuse: \(would.compactMap { $0["session"]?.stringValue }.joined(separator: " "))")
            }
            return lines.joined(separator: "\n")
        }
        if let sha = object["sha256"]?.stringValue,
           let path = object["path"]?.stringValue,
           object["bytes"]?.intValue != nil {
            return "\(path)  \(formatBytes(object["bytes"]?.intValue ?? 0))  sha256 \(sha.prefix(16))"
        }
        if let timing = object["timing"]?.objectValue,
           let phases = timing["phases"]?.arrayValue,
           object["session"] != nil {
            let label = timing["probe"]?.stringValue ?? "webkit"
            let parts = phases.compactMap { phase -> String? in
                guard let entry = phase.objectValue,
                      let name = entry["phase"]?.stringValue,
                      let ms = entry["ms"]?.intValue else { return nil }
                return "\(name) \(ms)ms"
            }
            return "flame (\(label))  \(parts.joined(separator: "  "))"
        }

        if let matches = object["matches"]?.arrayValue {
            if matches.isEmpty {
                if let near = object["near_misses"]?.arrayValue, !near.isEmpty {
                    return "no exact match; rerun with --fuzzy for near matches:\n"
                        + near.compactMap { $0["line"]?.stringValue }.joined(separator: "\n")
                }
                return "no matches"
            }
            let prefix = object["ambiguous"]?.boolValue == true ? "ambiguous; candidates:\n" : ""
            return prefix + matches.compactMap { $0["line"]?.stringValue }.joined(separator: "\n")
        }
        if let markdown = object["markdown"]?.stringValue, !markdown.isEmpty {
            return markdown
        }
        if let outline = object["outline"]?.arrayValue, object["matches"] == nil {
            if outline.isEmpty { return "no outline blocks" }
            return outline.compactMap(\.stringValue).joined(separator: "\n")
        }
        if object["type"]?.stringValue != nil, object["duration_ms"] != nil {
            let type = object["type"]?.stringValue ?? "?"
            let duration = object["duration_ms"]?.intValue ?? 0
            if let error = object["error"]?.stringValue {
                return "\(type) error: \(error)  (\(duration) ms)"
            }
            if let value = object["value"]?.stringValue {
                return "\(value)  (\(type), \(duration) ms)"
            }
            return prettyJSON(["value": object["value"] ?? .null]) + "\n  (\(type), \(duration) ms)"
        }
        if let categories = object["categories"]?.arrayValue, object["targets"] != nil {
            let names = categories.compactMap(\.stringValue).joined(separator: ", ")
            let target = object["nozzle"]?.stringValue ?? "profile"
            let mode = object["applied"]?.boolValue == true ? "cleared" : "would clear"
            var lines = ["\(mode) \(names) for \(target)"]
            lines.append("  cookies \(object["cookie_count"]?.intValue ?? 0), ember \(object["ember_count"]?.intValue ?? 0)")
            if let storage = object["storage"]?.objectValue {
                for (name, keys) in storage.sorted(by: { $0.key < $1.key }) {
                    lines.append("  storage \(name): \(keys.arrayValue?.count ?? 0) key(s)")
                }
            }
            return lines.joined(separator: "\n")
        }
        if let cookies = object["cookies"]?.arrayValue, object["categories"] == nil {
            if cookies.isEmpty { return "no cookies" }
            var lines = ["NAME  DOMAIN  PATH  SECURE"]
            for item in cookies {
                guard let cookie = item.objectValue else { continue }
                lines.append(
                    "\(cookie["name"]?.stringValue ?? "")  "
                        + "\(cookie["domain"]?.stringValue ?? "")  "
                        + "\(cookie["path"]?.stringValue ?? "")  "
                        + "\(cookie["secure"]?.boolValue == true ? "yes" : "no")"
                )
            }
            return lines.joined(separator: "\n")
        }
        if let cookie = object["cookie"]?.objectValue {
            return "\(cookie["name"]?.stringValue ?? "")=\(cookie["value"]?.stringValue ?? "")  \(cookie["domain"]?.stringValue ?? "")\(cookie["path"]?.stringValue ?? "")"
        }
        if let deleted = object["deleted"]?.intValue {
            return "deleted \(deleted) cookie(s)"
        }
        if let key = object["key"]?.stringValue, object["area"] != nil {
            if let value = object["value"]?.stringValue { return "\(key) = \(value)" }
            if object["applied"]?.boolValue == true { return "applied \(key)" }
        }
        if object["local"]?.objectValue != nil || object["session_storage"]?.objectValue != nil {
            let local = object["local"]?.objectValue ?? [:]
            let session = object["session_storage"]?.objectValue ?? [:]
            var lines = ["LOCAL"]
            if local.isEmpty { lines.append("  (empty)") }
            for (key, value) in local.sorted(by: { $0.key < $1.key }) {
                lines.append("  \(key) = \(value.stringValue ?? "")")
            }
            lines.append("SESSION")
            if session.isEmpty { lines.append("  (empty)") }
            for (key, value) in session.sorted(by: { $0.key < $1.key }) {
                lines.append("  \(key) = \(value.stringValue ?? "")")
            }
            return lines.joined(separator: "\n")
        }
        if let request = object["request"]?.objectValue, let response = object["response"]?.objectValue {
            var lines = ["REQUEST"]
            for (key, value) in request.sorted(by: { $0.key.lowercased() < $1.key.lowercased() }) {
                lines.append("  \(key): \(value.stringValue ?? "")")
            }
            lines.append("RESPONSE")
            for (key, value) in response.sorted(by: { $0.key.lowercased() < $1.key.lowercased() }) {
                lines.append("  \(key): \(value.stringValue ?? "")")
            }
            if let redacted = object["redacted"]?.arrayValue, !redacted.isEmpty {
                lines.append("redacted: \(redacted.compactMap(\.stringValue).joined(separator: ", "))")
            }
            return lines.joined(separator: "\n")
        }
        if let nozzles = object["nozzles"]?.arrayValue {
            if nozzles.isEmpty { return "no nozzles" }
            var lines = ["NAME  BLUE  USER-AGENT"]
            for item in nozzles {
                guard let nozzle = item.objectValue else { continue }
                lines.append(
                    "\(nozzle["name"]?.stringValue ?? "")  "
                        + "\(nozzle["blue"]?.boolValue == true ? "yes" : "no")  "
                        + "\(nozzle["user_agent"]?.stringValue ?? "")"
                )
            }
            return lines.joined(separator: "\n")
        }
        if let fingerprint = object["fingerprint"]?.stringValue, let _ = object["cookies_imported"]?.intValue {
            let name = object["nozzle"]?["name"]?.stringValue ?? "nozzle"
            return "imported \(name); \(object["cookies_imported"]?.intValue ?? 0) cookie(s), storage \(object["storage_applied"]?.boolValue == true ? "applied" : "deferred"); key \(fingerprint.prefix(16))"
        }
        if let path = object["path"]?.stringValue, object["manifest_path"] != nil {
            return "\(path)  \(object["assets"]?.intValue ?? 0) asset(s), \(object["inlined"]?.intValue ?? 0) inlined, \(object["failed"]?.intValue ?? 0) failed  \(formatBytes(object["bytes"]?.intValue ?? 0))"
        }
        if let fingerprint = object["fingerprint"]?.stringValue, let path = object["path"]?.stringValue {
            return "\(path)  \(object["cookies"]?.intValue ?? 0) cookie(s)  key \(fingerprint.prefix(16))"
        }
        if let nozzle = object["nozzle"]?.objectValue, object["request"] == nil {
            let name = nozzle["name"]?.stringValue ?? "?"
            let blue = nozzle["blue"]?.boolValue == true ? " blue" : ""
            let synthetic = nozzle["synthetic"]?.boolValue == true ? " (synthetic)" : ""
            let ua = nozzle["user_agent"]?.stringValue.map { "  ua \($0)" } ?? ""
            return "nozzle \(name)\(blue)\(synthetic)\(ua)"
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
            lines.append("  rss ceiling \(formatBytes(object["rss_ceiling_bytes"]?.intValue ?? 0))  idle rss \(formatBytes(object["idle_rss_bytes"]?.intValue ?? 0))")
            lines.append("  \(object["session_count"]?.intValue ?? 0) session(s) would drop; \(object["ember_entries"]?.intValue ?? 0) ember entries")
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
            var lines = [sessions.isEmpty ? "no sessions" : "ID    AGE     LAST    SESSION RSS    TITLE — URL"]
            for item in sessions {
                guard let session = item.objectValue else { continue }
                let id = session["id"]?.stringValue ?? "?"
                let age = formatSeconds(session["age_seconds"]?.doubleValue ?? 0)
                let last = formatSeconds(session["last_action_seconds_ago"]?.doubleValue ?? 0)
                let rss = session["rss_bytes"]?.intValue.map(formatBytes) ?? "n/a"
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
            if let rss = object["rss_bytes"]?.intValue {
                let footprint = object["physical_footprint_bytes"]?.intValue
                    .map(formatBytes) ?? "unavailable"
                lines.append("daemon RSS \(formatBytes(rss)); physical footprint \(footprint)")
            } else {
                lines.append("daemon memory measurement unavailable")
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
                    let stability = object["rss_stability"]?.stringValue ?? "unknown"
                    lines.append("  daemon RSS \(formatBytes(before)) -> \(formatBytes(after)) (\(stability))")
                    if let change = object["rss_net_change_bytes"]?.intValue {
                        let direction = change > 0 ? "+" : ""
                        lines.append("  process RSS change \(direction)\(change) bytes")
                    }
                    if let footprintBefore = object["physical_footprint_before_bytes"]?.intValue,
                       let footprintAfter = object["physical_footprint_after_bytes"]?.intValue
                    {
                        let footprintStability =
                            object["physical_footprint_stability"]?.stringValue ?? "unknown"
                        lines.append("  daemon physical footprint \(formatBytes(footprintBefore)) -> \(formatBytes(footprintAfter)) (\(footprintStability))")
                    }
                } else {
                    lines.append("  daemon RSS unavailable (\(object["rss_stability"]?.stringValue ?? "unknown"))")
                }
                lines.append("  \(object["pages_surviving"]?.intValue ?? 0) session(s) surviving")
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

    private static func renderForms(_ object: JSONObject) -> String {
        var lines: [String] = []
        let forms = object["forms"]?.arrayValue ?? []
        if forms.isEmpty {
            lines.append("no forms")
        }
        for value in forms {
            guard let form = value.objectValue else { continue }
            let key = form["key"]?.stringValue ?? "?"
            let label = form["name"]?.stringValue ?? form["id"]?.stringValue ?? ""
            let valid = form["submittable"]?.boolValue == true ? "ready" : "blocked"
            lines.append("form \(key) \(label)  \(valid)")
            if let action = form["action"]?.stringValue, !action.isEmpty {
                lines.append("  \(form["method"]?.stringValue ?? "get") \(action)")
            }
            for fieldValue in form["fields"]?.arrayValue ?? [] {
                guard let field = fieldValue.objectValue else { continue }
                var markers: [String] = []
                if field["required"]?.boolValue == true { markers.append("required") }
                if field["missing"]?.boolValue == true { markers.append("MISSING") }
                if field["sensitive"]?.boolValue == true { markers.append("secret") }
                if field["disabled"]?.boolValue == true { markers.append("disabled") }
                if field["validity"]?.stringValue == "invalid" { markers.append("invalid") }
                let suffix = markers.isEmpty ? "" : "  [\(markers.joined(separator: ","))]"
                let name = field["name"]?.stringValue ?? field["label"]?.stringValue ?? ""
                lines.append("  \(field["block"]?.stringValue ?? "?")  \(field["role"]?.stringValue ?? "")  \(name)\(suffix)")
                if let message = field["validation_message"]?.stringValue, !message.isEmpty {
                    lines.append("      \(message)")
                }
            }
            for submit in form["submit_controls"]?.arrayValue ?? [] {
                guard let control = submit.objectValue else { continue }
                lines.append("  submit \(control["block"]?.stringValue ?? "?")  \(control["name"]?.stringValue ?? "")")
            }
            if let missing = form["missing_required"]?.arrayValue, !missing.isEmpty {
                lines.append("  missing: \(missing.compactMap(\.stringValue).joined(separator: " "))")
            }
        }
        if let unbound = object["unbound_fields"]?.arrayValue, !unbound.isEmpty {
            lines.append("unbound fields: \(unbound.count)")
        }
        return lines.joined(separator: "\n")
    }

    private static func renderCollect(_ object: JSONObject) -> String {
        let pages = object["pages"]?.arrayValue ?? []
        var lines = [
            "\(object["result_count"]?.intValue ?? 0) result(s), \(object["duplicate_count"]?.intValue ?? 0) duplicate(s), \(object["failure_count"]?.intValue ?? 0) failure(s)  (\(object["elapsed_ms"]?.intValue ?? 0) ms, concurrency \(object["concurrency"]?.intValue ?? 1))",
        ]
        for value in pages {
            guard let page = value.objectValue else { continue }
            let status = page["status"]?.stringValue ?? "?"
            var line = "  \(status)  \(page["url"]?.stringValue ?? "")"
            if let dup = page["duplicate_of"]?.stringValue { line += "  duplicate of \(dup)" }
            if let error = page["error_message"]?.stringValue { line += "  \(error)" }
            if let title = page["title"]?.stringValue, !title.isEmpty, status == "ok" {
                line += "  — \(title)"
            }
            lines.append(line)
        }
        if object["partial"]?.boolValue == true { lines.append("partial: some pages failed") }
        return lines.joined(separator: "\n")
    }

    private static func renderDiagnose(_ object: JSONObject) -> String {
        let navigation = object["navigation"]?.objectValue ?? [:]
        let dom = object["dom"]?.objectValue ?? [:]
        let console = object["console"]?.objectValue ?? [:]
        let resources = object["resources"]?.objectValue ?? [:]
        var lines = [
            "\(object["session"]?.stringValue ?? "?")  \(object["url"]?.stringValue ?? "")",
            "  \(object["title"]?.stringValue ?? "")",
            "  status \(object["http_status"]?.intValue.map(String.init) ?? "?")  nav \(navigation["status"]?.stringValue ?? "?")  ready \(dom["ready_state"]?.stringValue ?? "?")  loading \(object["loading"]?.boolValue == true ? "yes" : "no")",
            "  console \(console["errors"]?.arrayValue?.count ?? 0) error(s), \(console["warnings"]?.arrayValue?.count ?? 0) warning(s)  resources \(resources["count"]?.intValue ?? 0)  \(formatBytes(resources["transfer_bytes"]?.intValue ?? 0))",
        ]
        for error in (console["errors"]?.arrayValue ?? []).prefix(5) {
            guard let entry = error.objectValue else { continue }
            lines.append("  ! \(entry["message"]?.stringValue ?? "")")
        }
        for resource in (resources["failed"]?.arrayValue ?? []).prefix(5) {
            guard let entry = resource.objectValue else { continue }
            lines.append("  failed \(entry["status"]?.intValue ?? 0) \(entry["name"]?.stringValue ?? "")")
        }
        return lines.joined(separator: "\n")
    }

    private static func renderMonitor(_ object: JSONObject) -> String {
        let condition = object["condition"]?.objectValue ?? [:]
        let kind = condition["kind"]?.stringValue ?? "?"
        let value = condition["value"]?.stringValue ?? condition["block"]?.stringValue ?? ""
        var lines = [
            "\(object["met"]?.boolValue == true ? "met" : "not met")  \(kind) \(value)  after \(object["elapsed_ms"]?.intValue ?? 0) ms / \(object["polls"]?.intValue ?? 0) poll(s)",
        ]
        if let block = object["block"]?.stringValue { lines.append("  block \(block)") }
        if let before = object["before"]?.stringValue { lines.append("  before: \(before)") }
        if let after = object["after"]?.stringValue { lines.append("  after:  \(after)") }
        if let diff = object["diff_text"]?.stringValue, !diff.isEmpty { lines.append(diff) }
        return lines.joined(separator: "\n")
    }

    private static func renderApprovals(_ object: JSONObject) -> String {
        let approvals = object["approvals"]?.arrayValue ?? []
        if approvals.isEmpty { return "no approvals" }
        var lines = ["ID                STATUS     ACTION    TARGET"]
        for value in approvals {
            guard let approval = value.objectValue else { continue }
            let id = approval["id"]?.stringValue ?? "?"
            let status = approval["status"]?.stringValue ?? "?"
            let action = approval["action"]?.stringValue ?? ""
            let target = approval["target"]?.stringValue ?? ""
            let expired = approval["expired"]?.boolValue == true ? " expired" : ""
            lines.append("\(id.padding(toLength: 18, withPad: " ", startingAt: 0)) \(status.padding(toLength: 10, withPad: " ", startingAt: 0)) \(action.padding(toLength: 9, withPad: " ", startingAt: 0)) \(target)\(expired)")
        }
        lines.append("pending \(object["pending"]?.intValue ?? 0)")
        return lines.joined(separator: "\n")
    }

    private static func renderMemoryList(_ object: JSONObject) -> String {
        let domains = object["domains"]?.arrayValue ?? []
        if domains.isEmpty { return "site memory is empty" }
        var lines = ["HOST  ENTRIES"]
        for value in domains {
            guard let domain = value.objectValue else { continue }
            lines.append("\(domain["host"]?.stringValue ?? "?")  \(domain["entries"]?.intValue ?? 0)")
        }
        lines.append("\(object["entry_count"]?.intValue ?? 0) entr(ies), \(formatBytes(object["bytes"]?.intValue ?? 0)), enabled \(object["enabled"]?.boolValue == true ? "yes" : "no")")
        return lines.joined(separator: "\n")
    }

    private static func renderMemoryShow(_ object: JSONObject) -> String {
        let domain = object["domain"]?.objectValue ?? [:]
        var lines = ["\(domain["host"]?.stringValue ?? "?")  \(domain["entries"]?.intValue ?? 0) entry(ies)"]
        for value in object["entries"]?.arrayValue ?? [] {
            guard let entry = value.objectValue else { continue }
            var line = "  \(entry["role"]?.stringValue ?? "")  \(entry["name"]?.stringValue ?? "")"
            if let href = entry["href"]?.stringValue { line += "  \(href)" }
            if entry["sensitive"]?.boolValue == true { line += "  [secret field]" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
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
