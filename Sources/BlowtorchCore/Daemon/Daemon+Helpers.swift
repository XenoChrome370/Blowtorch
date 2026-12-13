import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Shared request helpers and address parsing.
extension Daemon {
    // MARK: - Helpers

    enum SessionLookup {
        case found(TorchSession)
        case failure(JSONObject)
    }

    struct ResolvedNozzle {
        var identity: NozzleIdentity?
        var name: String
        var blue: Bool
    }

    /// Resolve the nozzle an ignite or URL-read burns through. Named nozzles are
    /// created on first use; `default` and `none` are synthetic.
    func resolveNozzle(_ request: WireRequest, defaults: JSONObject) throws -> ResolvedNozzle {
        let requested = request.options["nozzle"]?.stringValue
            ?? defaults["nozzle"]?.stringValue
            ?? configStore.config.defaultNozzle
        let requestedBlue = request.options["blue"]?.boolValue ?? defaults["blue"]?.boolValue

        if NozzleIdentity.syntheticNames.contains(requested) {
            return ResolvedNozzle(
                identity: nil,
                name: requested,
                blue: requestedBlue ?? (requested == "none")
            )
        }
        guard let identity = try nozzles.resolve(requested) else {
            return ResolvedNozzle(identity: nil, name: requested, blue: requestedBlue ?? false)
        }
        return ResolvedNozzle(
            identity: identity,
            name: requested,
            blue: requestedBlue ?? identity.blue
        )
    }

    func requireSession(_ request: WireRequest, verb: String) -> SessionLookup {
        guard let id = request.arguments.first ?? request.options["session"]?.stringValue else {
            return .failure(Wire.failure(.badArguments, message: "\(verb) needs a session id", hint: "bt ps"))
        }
        guard let session = sessions.session(id: id) else {
            return .failure(Wire.failure(.notFound, message: "no session \(id)", hint: "bt ps"))
        }
        return .found(session)
    }

    func actionResponse(
        sessionID: String,
        block: String?,
        result: TorchSession.PageActionResult
    ) -> JSONObject {
        var fields = result.jsonObject
        fields["session"] = .string(sessionID)
        if let block { fields["block"] = .string(block) }
        fields["source"] = .string("network")
        if let error = actionFailure(result.result, block: block) {
            return Wire.failure(error, fields: fields)
        }
        return Wire.success(fields)
    }

    func actionFailure(_ result: String, block: String?) -> WireError? {
        switch result {
        case "ok":
            return nil
        case "missing":
            return WireError(.blockNotFound, "no block \(block ?? "?")", hint: "bt outline")
        case "not-field":
            return WireError(.badArguments, "block \(block ?? "?") is not a text field")
        case "not-select":
            return WireError(.badArguments, "block \(block ?? "?") is not a select")
        case "missing-option":
            return WireError(.badArguments, "the select has no such option")
        case "not-file":
            return WireError(.badArguments, "block \(block ?? "?") is not a file input")
        case "panel-timeout":
            return WireError(.pageFailure, "the file chooser did not open")
        case "error":
            return WireError(.pageFailure, "the page rejected the action")
        default:
            return WireError(.pageFailure, "action returned \(result)")
        }
    }

    func failureResponse(_ failure: PageFailure, timeoutSeconds: TimeInterval) -> JSONObject {
        switch failure {
        case .timeout:
            return Wire.failure(
                .timeout,
                message: "navigation timed out after \(Int(timeoutSeconds))s",
                hint: "retry with --timeout \(Int(timeoutSeconds) * 2)s or a lighter page"
            )
        case .transport(let message):
            return Wire.failure(.pageFailure, message: message)
        case .http(let status):
            return Wire.failure(.pageFailure, message: "HTTP \(status)", hint: "the server answered with an error status")
        }
    }

    func socketFacts() -> JSONObject {
        var info = stat()
        let exists = stat(paths.socket.path, &info) == 0
        guard exists else {
            return [
                "path": .string(paths.socket.path),
                "exists": .bool(false),
                "permissions": .null,
                "owner_ok": .bool(false),
            ]
        }
        let mode = info.st_mode & 0o777
        return [
            "path": .string(paths.socket.path),
            "exists": .bool(true),
            "permissions": .string(String(format: "0%03o", mode)),
            "owner_ok": .bool(info.st_uid == getuid()),
        ]
    }

    func check(
        name: String,
        pass: Bool,
        detail: String,
        value: JSONValue? = nil,
        budget: JSONValue? = nil
    ) -> JSONObject {
        var object: JSONObject = [
            "name": .string(name),
            "pass": .bool(pass),
            "detail": .string(detail),
        ]
        if let value { object["value"] = value }
        if let budget { object["budget"] = budget }
        return object
    }

    public static func normalizeURL(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") {
            // A colon before the path is a scheme, not a port. `example.com:8080`
            // still gets https; `mailto:` and `file:` are rejected below.
            if let colon = text.firstIndex(of: ":") {
                let after = text.index(after: colon)
                let isPort = after < text.endIndex && text[after].isNumber
                if !isPort { return nil }
            }
            text = "https://" + text
        }
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              let url = components.url
        else { return nil }
        return url
    }
}
