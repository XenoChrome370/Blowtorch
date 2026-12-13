import BlowtorchProtocol
import Foundation

/// `bt mcp` speaks the Model Context Protocol over stdio: one JSON-RPC 2.0
/// object per line, tools that map onto the CLI contract, and no HTTP, ports, or
/// browser download. The handler is separable from the transport so it can be
/// tested without a daemon.
enum MCP {
    typealias Sender = (WireRequest) throws -> JSONObject

    static func run(paths: BlowtorchPaths) -> Int32 {
        let client = DaemonClient(paths: paths, timeout: 60)
        let send: Sender = { request in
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
            if let response = handle(request, send: send) {
                writeLine(response)
            }
        }
        return ExitCode.ok.rawValue
    }

    static func handle(_ request: JSONObject, send: Sender) -> JSONObject? {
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
            return toolCall(id: id, params: params, send: send)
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
            properties: ["session": stringSchema("Session id returned by ignite.")],
            required: ["session"]
        ),
        tool(
            name: "click",
            description: "Click an element addressed by a block id from beam.",
            properties: [
                "session": stringSchema("Session id."),
                "block": stringSchema("Block id such as b12."),
            ],
            required: ["session", "block"]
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
        .object(["type": .string("string"), "description": .string(description)])
    }

    private static func toolCall(id: JSONValue, params: JSONObject, send: Sender) -> JSONObject? {
        guard let name = params["name"]?.stringValue else {
            return errorResponse(id: id, code: -32602, message: "tools/call needs a name")
        }
        let arguments = params["arguments"]?.objectValue ?? [:]
        let request: WireRequest
        switch name {
        case "ignite":
            guard let url = arguments["url"]?.stringValue else {
                return toolResult(id: id, response: Wire.failure(.badArguments, message: "ignite needs a url"))
            }
            request = WireRequest(verb: "ignite", arguments: [url])
        case "beam":
            guard let session = arguments["session"]?.stringValue else {
                return toolResult(id: id, response: Wire.failure(.badArguments, message: "beam needs a session"))
            }
            request = WireRequest(verb: "read", arguments: [session])
        case "click":
            guard let session = arguments["session"]?.stringValue,
                  let block = arguments["block"]?.stringValue
            else {
                return toolResult(id: id, response: Wire.failure(.badArguments, message: "click needs a session and block"))
            }
            request = WireRequest(verb: "click", arguments: [session, block])
        case "flicker":
            guard let session = arguments["session"]?.stringValue else {
                return toolResult(id: id, response: Wire.failure(.badArguments, message: "flicker needs a session"))
            }
            var options: JSONObject = [:]
            if let since = arguments["since"]?.stringValue { options["since"] = .string(since) }
            request = WireRequest(verb: "flicker", arguments: [session], options: options)
        case "snuff":
            guard let session = arguments["session"]?.stringValue else {
                return toolResult(id: id, response: Wire.failure(.badArguments, message: "snuff needs a session"))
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
        return toolResult(id: id, response: response)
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

    private static func toolResult(id: JSONValue, response: JSONObject) -> JSONObject {
        let text = (try? NDJSON.encodeLineString(response)) ?? "{\"ok\":false}"
        return successResponse(id: id, result: [
            "content": .array([
                .object(["type": .string("text"), "text": .string(text)]),
            ]),
            "isError": .bool(!Wire.isOK(response)),
        ])
    }

    private static func writeLine(_ object: JSONObject) {
        guard let line = try? NDJSON.encodeLineString(object) else { return }
        FileHandle.standardOutput.write(Data(line.utf8))
    }
}
