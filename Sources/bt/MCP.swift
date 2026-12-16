import BlowtorchProtocol
import BlowtorchClient
import Foundation

/// `bt mcp` speaks Model Context Protocol over stdio and maps browser tools onto
/// the same daemon contract as the CLI.
enum MCP {
    typealias Sender = (WireRequest) throws -> JSONObject

    static func run(paths: BlowtorchPaths) -> Int32 {
        let send: Sender = { request in
            let timeout: TimeInterval
            switch request.verb {
            case "collect": timeout = 900
            case "monitor", "watch": timeout = 320
            case "ignite", "goto", "back", "forward", "reload", "act": timeout = 120
            default: timeout = 60
            }
            let client = DaemonClient(paths: paths, timeout: timeout)
            do {
                return try client.send(request)
            } catch let error as WireError {
                return Wire.failure(error)
            } catch {
                return Wire.failure(.daemonUnavailable, message: error.localizedDescription)
            }
        }

        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            guard let data = line.data(using: .utf8),
                  let value = try? JSONDecoder().decode(JSONValue.self, from: data),
                  let request = value.objectValue
            else {
                writeLine(errorResponse(id: .null, code: -32700, message: "parse error"))
                continue
            }
            if let response = handle(request, send: send, paths: paths) {
                writeLine(response)
            }
        }
        return ExitCode.ok.rawValue
    }

    static func handle(
        _ request: JSONObject,
        send: Sender,
        paths: BlowtorchPaths? = nil
    ) -> JSONObject? {
        let id = request["id"] ?? .null
        guard let method = request["method"]?.stringValue else {
            return errorResponse(id: id, code: -32600, message: "missing method")
        }
        let params = request["params"]?.objectValue ?? [:]
        let isNotification = request["id"] == nil

        switch method {
        case "initialize":
            let requested = params["protocolVersion"]?.stringValue ?? "2024-11-05"
            return successResponse(id: id, result: [
                "protocolVersion": .string(requested),
                "capabilities": .object(["tools": .object([:])]),
                "serverInfo": .object([
                    "name": .string("blowtorch"),
                    "version": .string(BlowtorchVersion.current),
                ]),
            ])
        case "notifications/initialized", "initialized":
            return nil
        case "ping":
            if isNotification { return nil }
            return successResponse(id: id, result: [:])
        case "tools/list":
            return successResponse(id: id, result: ["tools": .array(tools)])
        case "tools/call":
            return toolCall(id: id, params: params, send: send, paths: paths)
        default:
            return errorResponse(id: id, code: -32601, message: "unknown method '\(method)'")
        }
    }

    // MARK: - Tools

    static let tools: [JSONValue] = [
        tool(
            name: "ignite",
            description: "Open a URL in a new off-screen session and return its id.",
            properties: ["url": stringSchema("The http(s) URL to open.")],
            required: ["url"]
        ),
        tool(
            name: "beam",
            description: "Read a session's page as text with stable block ids.",
            properties: [
                "session": stringSchema("Session id returned by ignite."),
                "max": integerSchema("Maximum number of blocks."),
                "cursor": stringSchema("Pagination cursor from a prior beam."),
                "refresh": booleanSchema("Bypass the ember cache."),
            ],
            required: ["session"]
        ),
        tool(
            name: "outline",
            description: "List page headings and interactive elements with block ids.",
            properties: [
                "session": stringSchema("Session id."),
                "max": integerSchema("Maximum number of outline items."),
                "cursor": stringSchema("Pagination cursor from a prior outline."),
            ],
            required: ["session"]
        ),
        tool(
            name: "find",
            description: "Find page text and return matching block ids with context.",
            properties: [
                "session": stringSchema("Session id."),
                "text": stringSchema("Text to find."),
                "regex": booleanSchema("Interpret text as a regular expression."),
                "max": integerSchema("Maximum number of matches."),
                "cursor": stringSchema("Pagination cursor from a prior find."),
            ],
            required: ["session", "text"]
        ),
        tool(
            name: "locate",
            description: "Resolve a semantic target by role and accessible name to a block id. Exact matches win; ambiguity returns candidates.",
            properties: [
                "session": stringSchema("Session id."),
                "role": stringSchema("Role such as button, link, textbox, select, checkbox."),
                "name": stringSchema("Accessible name; exact by default."),
                "text": stringSchema("Visible text to match."),
                "href": stringSchema("Link destination substring."),
                "fuzzy": booleanSchema("Allow explicit fuzzy matching."),
                "max": integerSchema("Maximum candidates."),
                "nth": integerSchema("Explicit zero-based candidate selection."),
                "memory": booleanSchema("Consult local site memory after live validation."),
            ],
            required: ["session"]
        ),
        tool(
            name: "act",
            description: "Act on a semantic target (click, fill, select, press, upload) without discovering a block id first.",
            properties: [
                "session": stringSchema("Session id."),
                "role": stringSchema("Role such as button, link, textbox, select, checkbox."),
                "name": stringSchema("Accessible name; exact by default."),
                "text": stringSchema("Visible text to match."),
                "href": stringSchema("Link destination substring."),
                "action": stringSchema("click (default), fill, select, press, or upload."),
                "value": stringSchema("Text for fill or option for select."),
                "key": stringSchema("Key for action press."),
                "files": arraySchema("string", "Local file paths for action upload."),
                "fuzzy": booleanSchema("Allow explicit fuzzy matching."),
                "nth": integerSchema("Explicit zero-based candidate selection."),
                "approval_id": stringSchema("An id a person approved; agents cannot create or approve one."),
                "requires_approval": booleanSchema("Ask for human approval before acting."),
                "reason": stringSchema("Why the action needs approval."),
                "memory": booleanSchema("Consult local site memory after live validation."),
                "learn": booleanSchema("Remember the successful target when site memory is enabled."),
            ],
            required: ["session"]
        ),
        tool(
            name: "forms",
            description: "Return form boundaries, fields, validation state, submit controls, and missing required values.",
            properties: [
                "session": stringSchema("Session id."),
                "form": stringSchema("Only this form key, id, or name."),
            ],
            required: ["session"]
        ),
        tool(
            name: "monitor",
            description: "Wait for one bounded page condition and return meaningful changes. Polls locally; no background service.",
            properties: [
                "session": stringSchema("Session id."),
                "until_text": stringSchema("Stop when this text appears."),
                "until_gone": stringSchema("Stop when this text disappears."),
                "until_changed": stringSchema("Stop when this block id's text or state changes."),
                "until_url": stringSchema("Stop when the URL equals this value."),
                "until_title": stringSchema("Stop when the title contains this text."),
                "until_any_change": booleanSchema("Stop on any beam content change."),
                "timeout_ms": integerSchema("Overall timeout; defaults to 30000."),
                "poll_ms": integerSchema("Local DOM poll interval; defaults to 500."),
                "max_polls": integerSchema("Hard cap on observations."),
            ],
            required: ["session"]
        ),
        tool(
            name: "collect",
            description: "Research explicit URLs with controlled concurrency, provenance, and deduplication. URL discovery is the caller's job.",
            properties: [
                "urls": arraySchema("string", "Explicit http(s) URLs to visit."),
                "concurrency": integerSchema("Parallel pages, 1-8, capped by max_concurrency."),
                "max_blocks": integerSchema("Blocks retained per page."),
                "max_chars": integerSchema("Text retained per page."),
                "keep": booleanSchema("Leave each session running."),
                "nozzle": stringSchema("Identity used for every page."),
                "ignore_robots": booleanSchema("Skip robots.txt for pages you own."),
            ],
            required: ["urls"]
        ),
        tool(
            name: "diagnose",
            description: "Explain a page with URL, HTTP status, DOM readiness, console errors, and Performance Resource Timing.",
            properties: ["session": stringSchema("Session id.")],
            required: ["session"]
        ),
        tool(
            name: "memory",
            description: "Inspect or learn optional local site memory. Agents cannot delete every domain.",
            properties: [
                "action": stringSchema("list, show, learn, forget, or stats."),
                "session": stringSchema("Session id for learn."),
                "host": stringSchema("Host for show or forget."),
                "key": stringSchema("One remembered entry to forget."),
            ],
            required: ["action"]
        ),
        tool(
            name: "click",
            description: "Click an element addressed by a block id from beam or outline.",
            properties: [
                "session": stringSchema("Session id."),
                "block": stringSchema("Block id such as b12."),
            ],
            required: ["session", "block"]
        ),
        tool(
            name: "fill",
            description: "Enter text into a form element addressed by block id.",
            properties: [
                "session": stringSchema("Session id."),
                "block": stringSchema("Form element block id."),
                "text": stringSchema("Text to enter."),
            ],
            required: ["session", "block", "text"]
        ),
        tool(
            name: "press",
            description: "Press a supported key, optionally on a block id.",
            properties: [
                "session": stringSchema("Session id."),
                "key": stringSchema("Key name, such as Enter, Escape, Tab, or ArrowDown."),
                "on": stringSchema("Optional block id to focus before pressing the key."),
            ],
            required: ["session", "key"]
        ),
        tool(
            name: "select",
            description: "Choose an option in a select element addressed by block id.",
            properties: [
                "session": stringSchema("Session id."),
                "block": stringSchema("Select element block id."),
                "option": stringSchema("Option label or value."),
            ],
            required: ["session", "block", "option"]
        ),
        tool(
            name: "wait_for",
            description: "Wait until matching text appears in the page.",
            properties: [
                "session": stringSchema("Session id."),
                "text": stringSchema("Text to wait for."),
                "timeout_ms": integerSchema("Timeout in milliseconds; defaults to 10000."),
                "poll_ms": integerSchema("Polling interval in milliseconds; defaults to 200."),
            ],
            required: ["session", "text"]
        ),
        tool(
            name: "back",
            description: "Navigate the session to its previous page.",
            properties: ["session": stringSchema("Session id.")],
            required: ["session"]
        ),
        tool(
            name: "forward",
            description: "Navigate the session to its next page.",
            properties: ["session": stringSchema("Session id.")],
            required: ["session"]
        ),
        tool(
            name: "reload",
            description: "Reload the session's current page.",
            properties: ["session": stringSchema("Session id.")],
            required: ["session"]
        ),
        tool(
            name: "goto",
            description: "Navigate an existing session to an http(s) URL.",
            properties: [
                "session": stringSchema("Session id."),
                "url": stringSchema("The http(s) URL to open."),
            ],
            required: ["session", "url"]
        ),
        tool(
            name: "look",
            description: "Capture a page screenshot and return it as image content.",
            properties: [
                "session": stringSchema("Session id."),
                "full": booleanSchema("Capture the full page instead of the viewport."),
            ],
            required: ["session"]
        ),
        tool(
            name: "flicker",
            description: "Return only the blocks that changed since a previous read.",
            properties: [
                "session": stringSchema("Session id."),
                "since": stringSchema("Content hash from a previous read, optional."),
            ],
            required: ["session"]
        ),
        tool(
            name: "snuff",
            description: "Tear down a session and report the memory it freed.",
            properties: ["session": stringSchema("Session id.")],
            required: ["session"]
        ),
    ]

    private static func tool(
        name: String,
        description: String,
        properties: JSONObject,
        required: [String]
    ) -> JSONValue {
        .object([
            "name": .string(name),
            "description": .string(description),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object(properties),
                "required": .array(required.map(JSONValue.string)),
                "additionalProperties": .bool(false),
            ]),
        ])
    }

    private static func stringSchema(_ description: String) -> JSONValue {
        schema(type: "string", description: description)
    }

    private static func integerSchema(_ description: String) -> JSONValue {
        schema(type: "integer", description: description)
    }

    private static func booleanSchema(_ description: String) -> JSONValue {
        schema(type: "boolean", description: description)
    }

    private static func arraySchema(_ item: String, _ description: String) -> JSONValue {
        .object([
            "type": .string("array"),
            "description": .string(description),
            "items": .object(["type": .string(item)]),
        ])
    }

    private static func schema(type: String, description: String) -> JSONValue {
        .object(["type": .string(type), "description": .string(description)])
    }

    private static func toolCall(
        id: JSONValue,
        params: JSONObject,
        send: Sender,
        paths: BlowtorchPaths?
    ) -> JSONObject? {
        guard let name = params["name"]?.stringValue else {
            return errorResponse(id: id, code: -32602, message: "tools/call needs a name")
        }
        let arguments = params["arguments"]?.objectValue ?? [:]
        var options: JSONObject = [:]
        let request: WireRequest

        switch name {
        case "ignite":
            guard let url = arguments["url"]?.stringValue else {
                return badArguments(id: id, "ignite needs a url")
            }
            request = WireRequest(verb: "ignite", arguments: [url])
        case "beam":
            guard let session = arguments["session"]?.stringValue else {
                return badArguments(id: id, "beam needs a session")
            }
            if let error = copyOptions(
                arguments,
                to: &options,
                integers: ["max"],
                strings: ["cursor"],
                booleans: ["refresh"]
            ) {
                return badArguments(id: id, error)
            }
            request = WireRequest(verb: "read", arguments: [session], options: options)
        case "outline":
            guard let session = arguments["session"]?.stringValue else {
                return badArguments(id: id, "outline needs a session")
            }
            if let error = copyOptions(arguments, to: &options, integers: ["max"], strings: ["cursor"]) {
                return badArguments(id: id, error)
            }
            request = WireRequest(verb: "outline", arguments: [session], options: options)
        case "find":
            guard let session = arguments["session"]?.stringValue,
                  let text = arguments["text"]?.stringValue
            else {
                return badArguments(id: id, "find needs a session and text")
            }
            if let error = copyOptions(
                arguments,
                to: &options,
                integers: ["max"],
                strings: ["cursor"],
                booleans: ["regex"]
            ) {
                return badArguments(id: id, error)
            }
            request = WireRequest(verb: "find", arguments: [session, text], options: options)
        case "locate":
            guard let session = arguments["session"]?.stringValue else {
                return badArguments(id: id, "locate needs a session")
            }
            if let error = copyOptions(
                arguments,
                to: &options,
                integers: ["max"],
                nonNegative: ["nth"],
                strings: ["role", "name", "text", "href"],
                booleans: ["fuzzy", "memory"]
            ) {
                return badArguments(id: id, error)
            }
            request = WireRequest(verb: "locate", arguments: [session], options: options)
        case "act":
            guard let session = arguments["session"]?.stringValue else {
                return badArguments(id: id, "act needs a session")
            }
            if let error = copyOptions(
                arguments,
                to: &options,
                integers: ["max"],
                nonNegative: ["nth"],
                strings: ["role", "name", "text", "href", "action", "value", "key", "approval_id", "reason"],
                booleans: ["fuzzy", "memory", "learn", "requires_approval"]
            ) {
                return badArguments(id: id, error)
            }
            if let value = arguments["requires_approval"]?.boolValue {
                options["require_approval"] = .bool(value)
                options.removeValue(forKey: "requires_approval")
            }
            if let reason = arguments["reason"]?.stringValue { options["approval_reason"] = .string(reason) }
            options.removeValue(forKey: "reason")
            if let files = arguments["files"] {
                guard let list = files.arrayValue, list.allSatisfy({ $0.stringValue != nil }) else {
                    return badArguments(id: id, "'files' must be an array of strings")
                }
                options["files"] = .array(list.compactMap(\.stringValue).map(JSONValue.string))
            }
            request = WireRequest(verb: "act", arguments: [session], options: options)
        case "forms":
            guard let session = arguments["session"]?.stringValue else {
                return badArguments(id: id, "forms needs a session")
            }
            if let error = copyOptions(arguments, to: &options, strings: ["form"]) {
                return badArguments(id: id, error)
            }
            request = WireRequest(verb: "forms", arguments: [session], options: options)
        case "monitor":
            guard let session = arguments["session"]?.stringValue else {
                return badArguments(id: id, "monitor needs a session")
            }
            if let error = copyOptions(
                arguments,
                to: &options,
                integers: ["timeout_ms", "poll_ms", "max_polls"],
                strings: ["until_text", "until_gone", "until_changed", "until_url", "until_title"],
                booleans: ["until_any_change"]
            ) {
                return badArguments(id: id, error)
            }
            request = WireRequest(verb: "monitor", arguments: [session], options: options)
        case "collect":
            guard let list = arguments["urls"]?.arrayValue, !list.isEmpty,
                  list.allSatisfy({ $0.stringValue != nil })
            else {
                return badArguments(id: id, "collect needs a non-empty 'urls' array")
            }
            if let error = copyOptions(
                arguments,
                to: &options,
                integers: ["concurrency", "max_blocks", "max_chars"],
                strings: ["nozzle"],
                booleans: ["keep", "ignore_robots"]
            ) {
                return badArguments(id: id, error)
            }
            request = WireRequest(
                verb: "collect",
                arguments: list.compactMap(\.stringValue),
                options: options
            )
        case "diagnose":
            guard let session = arguments["session"]?.stringValue else {
                return badArguments(id: id, "diagnose needs a session")
            }
            request = WireRequest(verb: "diagnose", arguments: [session])
        case "memory":
            guard let action = arguments["action"]?.stringValue else {
                return badArguments(id: id, "memory needs an action")
            }
            if let error = copyOptions(arguments, to: &options, strings: ["host", "key"]) {
                return badArguments(id: id, error)
            }
            var verbs = [action]
            if action == "learn", let session = arguments["session"]?.stringValue {
                verbs.append(session)
            } else if let host = arguments["host"]?.stringValue {
                verbs.append(host)
            } else if action == "show" || action == "forget" {
                return badArguments(id: id, "memory \(action) needs a host")
            }
            if let key = options["key"] { options["key"] = key }
            options["all"] = .bool(false)
            request = WireRequest(verb: "memory", arguments: verbs, options: options)
        case "click":
            guard let session = arguments["session"]?.stringValue,
                  let block = arguments["block"]?.stringValue
            else {
                return badArguments(id: id, "click needs a session and block")
            }
            request = WireRequest(verb: "click", arguments: [session, block])
        case "fill":
            guard let session = arguments["session"]?.stringValue,
                  let block = arguments["block"]?.stringValue,
                  let text = arguments["text"]?.stringValue
            else {
                return badArguments(id: id, "fill needs a session, block, and text")
            }
            request = WireRequest(verb: "fill", arguments: [session, block, text])
        case "press":
            guard let session = arguments["session"]?.stringValue,
                  let key = arguments["key"]?.stringValue
            else {
                return badArguments(id: id, "press needs a session and key")
            }
            if let error = copyOptions(arguments, to: &options, strings: ["on"]) {
                return badArguments(id: id, error)
            }
            request = WireRequest(verb: "press", arguments: [session, key], options: options)
        case "select":
            guard let session = arguments["session"]?.stringValue,
                  let block = arguments["block"]?.stringValue,
                  let option = arguments["option"]?.stringValue
            else {
                return badArguments(id: id, "select needs a session, block, and option")
            }
            request = WireRequest(verb: "select", arguments: [session, block, option])
        case "wait_for":
            guard let session = arguments["session"]?.stringValue,
                  let text = arguments["text"]?.stringValue
            else {
                return badArguments(id: id, "wait_for needs a session and text")
            }
            if let error = copyOptions(arguments, to: &options, integers: ["timeout_ms", "poll_ms"]) {
                return badArguments(id: id, error)
            }
            request = WireRequest(verb: "wait-for", arguments: [session, text], options: options)
        case "back", "forward", "reload":
            guard let session = arguments["session"]?.stringValue else {
                return badArguments(id: id, "\(name) needs a session")
            }
            if let error = copyOptions(
                arguments,
                to: &options,
                integers: ["timeout_ms"]
            ) {
                return badArguments(id: id, error)
            }
            request = WireRequest(verb: name, arguments: [session], options: options)
        case "goto":
            guard let session = arguments["session"]?.stringValue,
                  let url = arguments["url"]?.stringValue
            else {
                return badArguments(id: id, "goto needs a session and url")
            }
            if let error = copyOptions(arguments, to: &options, integers: ["timeout_ms"]) {
                return badArguments(id: id, error)
            }
            request = WireRequest(verb: "goto", arguments: [session, url], options: options)
        case "look":
            guard let session = arguments["session"]?.stringValue else {
                return badArguments(id: id, "look needs a session")
            }
            if let error = copyOptions(arguments, to: &options, booleans: ["full"]) {
                return badArguments(id: id, error)
            }
            request = WireRequest(verb: "look", arguments: [session], options: options)
        case "flicker":
            guard let session = arguments["session"]?.stringValue else {
                return badArguments(id: id, "flicker needs a session")
            }
            if let error = copyOptions(arguments, to: &options, strings: ["since"]) {
                return badArguments(id: id, error)
            }
            request = WireRequest(verb: "flicker", arguments: [session], options: options)
        case "snuff":
            guard let session = arguments["session"]?.stringValue else {
                return badArguments(id: id, "snuff needs a session")
            }
            request = WireRequest(verb: "snuff", arguments: [session])
        default:
            return errorResponse(id: id, code: -32602, message: "unknown tool '\(name)'")
        }

        let response: JSONObject
        do {
            response = try send(request)
        } catch let error as WireError {
            return toolResult(id: id, response: Wire.failure(error))
        } catch {
            return toolResult(id: id, response: Wire.failure(.daemonUnavailable, message: error.localizedDescription))
        }

        guard name == "look", Wire.isOK(response) else {
            return toolResult(id: id, response: response)
        }
        switch screenshotData(from: response, paths: paths) {
        case .success(let data):
            return toolResult(id: id, response: response, imageData: data)
        case .failure(let error):
            return toolResult(
                id: id,
                response: Wire.failure(error)
            )
        }
    }

    private static func copyOptions(
        _ arguments: JSONObject,
        to options: inout JSONObject,
        integers: [String] = [],
        nonNegative: [String] = [],
        strings: [String] = [],
        booleans: [String] = []
    ) -> String? {
        for key in integers {
            guard let value = arguments[key] else { continue }
            guard let integer = value.intValue, integer > 0 else {
                return "'\(key)' must be a positive integer"
            }
            options[key] = .int(integer)
        }
        for key in nonNegative {
            guard let value = arguments[key] else { continue }
            guard let integer = value.intValue, integer >= 0 else {
                return "'\(key)' must be a non-negative integer"
            }
            options[key] = .int(integer)
        }
        for key in strings {
            guard let value = arguments[key] else { continue }
            guard let string = value.stringValue else {
                return "'\(key)' must be a string"
            }
            options[key] = .string(string)
        }
        for key in booleans {
            guard let value = arguments[key] else { continue }
            guard let boolean = value.boolValue else {
                return "'\(key)' must be a boolean"
            }
            options[key] = .bool(boolean)
        }
        return nil
    }

    private static func screenshotData(
        from response: JSONObject,
        paths: BlowtorchPaths?
    ) -> Result<Data, WireError> {
        guard let paths, let path = response["path"]?.stringValue else {
            return .failure(WireError(.internalError, "look succeeded without a readable screenshot path"))
        }
        let directory = paths.looksDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let file = URL(fileURLWithPath: path).standardizedFileURL
        let resolvedFile = file.resolvingSymlinksInPath()
        let expectedResolvedFile = directory.appendingPathComponent(file.lastPathComponent)
        guard file.pathExtension.lowercased() == "png",
              file.deletingLastPathComponent().resolvingSymlinksInPath() == directory,
              resolvedFile == expectedResolvedFile,
              let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let data = try? Data(contentsOf: file)
        else {
            return .failure(WireError(.internalError, "look returned an invalid or unreadable screenshot path"))
        }
        return .success(data)
    }

    private static func badArguments(id: JSONValue, _ message: String) -> JSONObject {
        toolResult(id: id, response: Wire.failure(.badArguments, message: message))
    }

    // MARK: - JSON-RPC shapes

    private static func successResponse(id: JSONValue, result: JSONObject) -> JSONObject {
        ["jsonrpc": .string("2.0"), "id": id, "result": .object(result)]
    }

    private static func errorResponse(id: JSONValue, code: Int, message: String) -> JSONObject {
        [
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object(["code": .int(code), "message": .string(message)]),
        ]
    }

    private static func toolResult(
        id: JSONValue,
        response: JSONObject,
        imageData: Data? = nil
    ) -> JSONObject {
        let text = (try? NDJSON.encodeLineString(response)) ?? "{\"ok\":false}"
        var content: [JSONValue] = [
            .object(["type": .string("text"), "text": .string(text)]),
        ]
        if let imageData {
            content.append(.object([
                "type": .string("image"),
                "data": .string(imageData.base64EncodedString()),
                "mimeType": .string("image/png"),
            ]))
        }
        return successResponse(id: id, result: [
            "content": .array(content),
            "isError": .bool(!Wire.isOK(response)),
        ])
    }

    private static func writeLine(_ object: JSONObject) {
        guard let line = try? NDJSON.encodeLineString(object) else { return }
        FileHandle.standardOutput.write(Data(line.utf8))
    }
}
