import Foundation

/// Aggregated cost accounting for `bt ash stats`.
public struct AshStats: Equatable, Sendable {
    public var events = 0
    public var navigations = 0
    public var actions = 0
    public var sparks = 0
    public var fetches = 0
    public var solders = 0
    public var requests = 0
    public var blocked = 0
    public var bytes = 0
    public var sessions: Set<String> = []

    public var jsonObject: JSONObject {
        [
            "events": .int(events),
            "navigations": .int(navigations),
            "actions": .int(actions),
            "sparks": .int(sparks),
            "fetches": .int(fetches),
            "solders": .int(solders),
            "requests": .int(requests),
            "blocked": .int(blocked),
            "bytes": .int(bytes),
            "sessions": .int(sessions.count),
        ]
    }
}

/// One replayable action reconstructed from the audit trail.
public struct AshReplayStep: Equatable, Sendable {
    public var verb: String
    /// Arguments excluding the session id, which replay supplies after ignite.
    public var arguments: [String]
    public var options: JSONObject

    public init(verb: String, arguments: [String], options: JSONObject = [:]) {
        self.verb = verb
        self.arguments = arguments
        self.options = options
    }

    public var jsonObject: JSONObject {
        ["verb": .string(verb), "args": .array(arguments.map(JSONValue.string)), "options": .object(options)]
    }
}

/// Reads and summarizes `ash.jsonl`. This is file-side and side-effect free, so
/// both `bt ash tail|stats` (client) and `bt ash replay` (daemon) share it.
public enum AshReader {
    public static func load(url: URL) -> [JSONObject] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { try? NDJSON.decodeLine(String($0)) }
    }

    public static func events(in url: URL, session: String? = nil) -> [JSONObject] {
        let all = load(url: url)
        guard let session else { return all }
        return all.filter { $0["session"]?.stringValue == session }
    }

    public static func stats(_ events: [JSONObject]) -> AshStats {
        var stats = AshStats()
        for event in events {
            stats.events += 1
            if let session = event["session"]?.stringValue, !session.isEmpty {
                stats.sessions.insert(session)
            }
            stats.bytes += event["bytes"]?.intValue ?? 0
            switch event["event"]?.stringValue {
            case "navigate":
                stats.navigations += 1
                stats.requests += 1
            case "action":
                stats.actions += 1
            case "spark":
                stats.sparks += 1
            case "fetch":
                stats.fetches += 1
                stats.requests += 1
            case "solder":
                stats.solders += 1
            case "request":
                stats.requests += 1
            case "blocked":
                stats.blocked += 1
            default:
                break
            }
        }
        return stats
    }

    /// Rebuild the ordered action list for one session. The first step is always
    /// an ignite so replay starts from a fresh page and nozzle.
    public static func replayPlan(events: [JSONObject], session: String) -> [AshReplayStep] {
        let ordered = events.filter { $0["session"]?.stringValue == session }
        var steps: [AshReplayStep] = []
        var started = false

        for event in ordered {
            switch event["event"]?.stringValue {
            case "navigate":
                let verb = event["verb"]?.stringValue ?? "goto"
                let url = event["url"]?.stringValue ?? ""
                if !started {
                    steps.append(AshReplayStep(verb: "ignite", arguments: [url]))
                    started = true
                } else {
                    switch verb {
                    case "goto":
                        steps.append(AshReplayStep(verb: "goto", arguments: [url]))
                    case "back", "forward", "reload":
                        steps.append(AshReplayStep(verb: verb, arguments: []))
                    case "ignite":
                        // A second ignite starts a second session; replay keeps one
                        // session and treats it as a fresh start for this run.
                        steps.append(AshReplayStep(verb: "ignite", arguments: [url]))
                    default:
                        break
                    }
                }
            case "action":
                guard let verb = event["verb"]?.stringValue else { continue }
                var arguments: [String] = []
                var options: JSONObject = [:]
                switch verb {
                case "click":
                    if let block = event["block"]?.stringValue { arguments = [block] }
                case "fill":
                    arguments = [event["block"]?.stringValue ?? "", event["text"]?.stringValue ?? ""]
                case "select":
                    arguments = [event["block"]?.stringValue ?? "", event["option"]?.stringValue ?? ""]
                case "press":
                    arguments = [event["key"]?.stringValue ?? ""]
                    if let block = event["block"]?.stringValue { options["on"] = .string(block) }
                case "upload":
                    arguments = [event["block"]?.stringValue ?? ""]
                    arguments += event["files"]?.arrayValue?.compactMap(\.stringValue) ?? []
                case "act":
                    guard let action = event["action"]?.stringValue,
                          let locator = event["locator"]?.objectValue
                    else { continue }
                    var options: JSONObject = ["action": .string(action)]
                    for key in ["role", "name", "text", "href"] {
                        if let value = locator[key]?.stringValue, !value.isEmpty {
                            options[key] = .string(value)
                        }
                    }
                    if let fuzzy = locator["fuzzy"]?.boolValue, fuzzy {
                        options["fuzzy"] = .bool(true)
                    }
                    if let nth = locator["nth"]?.intValue {
                        options["nth"] = .int(nth)
                    }
                    switch action {
                    case "click":
                        break
                    case "fill", "select":
                        guard let value = event["value"]?.stringValue ?? event["text"]?.stringValue else {
                            // A redacted secret fill cannot be replayed faithfully.
                            continue
                        }
                        options["value"] = .string(value)
                    case "press":
                        guard let key = event["key"]?.stringValue else { continue }
                        options["key"] = .string(key)
                    case "upload":
                        let files = event["files"]?.arrayValue?.compactMap(\.stringValue) ?? []
                        guard !files.isEmpty else { continue }
                        options["files"] = .array(files.map(JSONValue.string))
                    default:
                        continue
                    }
                    steps.append(AshReplayStep(verb: "act", arguments: [], options: options))
                    continue
                default:
                    continue
                }
                if arguments.contains(where: { $0.isEmpty }) {
                    // A partial event cannot be replayed faithfully; skip it.
                    if verb != "press" { continue }
                }
                steps.append(AshReplayStep(verb: verb, arguments: arguments, options: options))
            case "spark":
                guard let expression = event["expression"]?.stringValue else { continue }
                var options: JSONObject = [:]
                if event["allow_net"]?.boolValue == true { options["allow_net"] = .bool(true) }
                steps.append(AshReplayStep(verb: "spark", arguments: [expression], options: options))
            default:
                continue
            }
        }

        if !started, let first = ordered.first, let url = first["url"]?.stringValue, !url.isEmpty {
            steps.insert(AshReplayStep(verb: "ignite", arguments: [url]), at: 0)
        }
        return steps
    }
}
