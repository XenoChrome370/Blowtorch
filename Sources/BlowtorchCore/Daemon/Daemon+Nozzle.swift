import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Nozzle management verbs.
extension Daemon {
    // MARK: - Nozzles

    func nozzleCommand(_ request: WireRequest) -> JSONObject {
        let action = request.arguments.first ?? "list"
        switch action {
        case "list":
            let stored = nozzles.list()
            return Wire.success([
                "nozzles": .array(stored.map { .object(nozzleJSON($0)) }),
                "count": .int(stored.count),
                "default": .string(configStore.config.defaultNozzle),
                "synthetic": .array([
                    .object(nozzleJSON(nil, name: "default")),
                    .object(nozzleJSON(nil, name: "none")),
                ]),
            ])
        case "create":
            guard request.arguments.count >= 2 else {
                return Wire.failure(.badArguments, message: "nozzle create needs a name", hint: "bt nozzle create research")
            }
            let name = request.arguments[1]
            var headers: [String: String] = [:]
            if let raw = request.options["header"]?.stringValue, let parsed = parseHeader(raw) {
                headers[parsed.name] = parsed.value
            }
            do {
                let identity = try nozzles.create(
                    name: name,
                    blue: request.options["blue"]?.boolValue ?? false,
                    userAgent: request.options["user_agent"]?.stringValue,
                    proxy: request.options["proxy"]?.stringValue,
                    headers: headers
                )
                log.info("nozzle created \(name)")
                return Wire.success([
                    "applied": .bool(true),
                    "nozzle": .object(nozzleJSON(identity)),
                ])
            } catch {
                return Wire.failure(.badArguments, message: error.localizedDescription)
            }
        case "rm", "remove":
            guard request.arguments.count >= 2 else {
                return Wire.failure(.badArguments, message: "nozzle rm needs a name")
            }
            let name = request.arguments[1]
            if request.options["dry"]?.boolValue == true {
                return Wire.success([
                    "applied": .bool(false),
                    "nozzle": .string(name),
                    "exists": .bool(nozzles.exists(name)),
                ])
            }
            guard request.options["yes"]?.boolValue == true else {
                return Wire.failure(
                    .policyRefused,
                    message: "nozzle rm is destructive and needs --yes",
                    hint: "bt nozzle rm \(name) --yes"
                )
            }
            guard nozzles.remove(name) else {
                return Wire.failure(.nozzleNotFound, message: "no nozzle '\(name)'")
            }
            log.info("nozzle removed \(name)")
            return Wire.success([
                "applied": .bool(true),
                "nozzle": .string(name),
                "removed": .bool(true),
            ])
        case "info":
            guard request.arguments.count >= 2 else {
                return Wire.failure(.badArguments, message: "nozzle info needs a name")
            }
            let name = request.arguments[1]
            if let identity = nozzles.load(name) {
                return Wire.success(["nozzle": .object(nozzleJSON(identity))])
            }
            guard NozzleIdentity.syntheticNames.contains(name) else {
                return Wire.failure(.nozzleNotFound, message: "no nozzle '\(name)'", hint: "bt nozzle list")
            }
            return Wire.success(["nozzle": .object(nozzleJSON(nil, name: name))])
        default:
            return Wire.failure(.badArguments, message: "unknown nozzle action '\(action)'", hint: "bt nozzle list|create|rm|info")
        }
    }

    func nozzleJSON(_ identity: NozzleIdentity?, name: String? = nil) -> JSONObject {
        if let identity {
            var object = identity.jsonObject
            object["path"] = .string(paths.nozzleDirectory(identity.name).path)
            return object
        }
        let synthetic = name ?? "default"
        return [
            "name": .string(synthetic),
            "created_at": .null,
            "updated_at": .null,
            "user_agent": .null,
            "proxy": .null,
            "headers": .object([:]),
            "blue": .bool(synthetic == "none"),
            "identifier": .null,
            "path": .null,
            "synthetic": .bool(true),
        ]
    }

    // MARK: - Nozzle handoff
}
