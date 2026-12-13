import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Ash — audit trail tail, stats, and replay.
extension Daemon {
    // MARK: - Ash

    func ashCommand(_ request: WireRequest) async -> JSONObject {
        let action = request.arguments.first ?? "tail"
        switch action {
        case "tail":
            ash.flush()
            let limit = max(0, request.options["lines"]?.intValue ?? 50)
            let session = request.options["session"]?.stringValue
            let events = AshReader.events(in: paths.ashLog, session: session)
            let window = Array(events.suffix(limit))
            return Wire.success([
                "events": .array(window.map(JSONValue.object)),
                "count": .int(window.count),
                "total": .int(events.count),
                "path": .string(paths.ashLog.path),
            ])
        case "stats":
            ash.flush()
            let events = AshReader.events(in: paths.ashLog, session: request.options["session"]?.stringValue)
            return Wire.success([
                "stats": .object(AshReader.stats(events).jsonObject),
                "path": .string(paths.ashLog.path),
            ])
        case "replay":
            return await ashReplay(request)
        default:
            return Wire.failure(.badArguments, message: "unknown ash action '\(action)'", hint: "bt ash tail|stats|replay")
        }
    }

    func ashReplay(_ request: WireRequest) async -> JSONObject {
        guard let sessionID = request.arguments.dropFirst().first ?? request.options["session"]?.stringValue else {
            return Wire.failure(.badArguments, message: "ash replay needs a session id", hint: "bt ash tail")
        }
        ash.flush()
        let events = AshReader.events(in: paths.ashLog, session: sessionID)
        guard !events.isEmpty else {
            return Wire.failure(.notFound, message: "no ash events for session \(sessionID)", hint: "bt ash tail")
        }
        let plan = AshReader.replayPlan(events: events, session: sessionID)
        guard !plan.isEmpty else {
            return Wire.failure(.notFound, message: "session \(sessionID) has nothing replayable")
        }
        if request.options["dry"]?.boolValue == true {
            return Wire.success([
                "applied": .bool(false),
                "source_session": .string(sessionID),
                "steps": .array(plan.map { .object($0.jsonObject) }),
            ])
        }

        var current: String?
        var executed = 0
        for step in plan {
            var options = step.options
            if let nozzle = request.options["nozzle"]?.stringValue {
                options["nozzle"] = .string(nozzle)
            }
            var arguments = step.arguments
            if step.verb == "ignite" {
                let response = await ignite(WireRequest(verb: "ignite", arguments: arguments, options: options))
                guard Wire.isOK(response), let id = response["session"]?.stringValue else {
                    return replayFailure(response, session: sessionID, step: executed + 1, verb: step.verb)
                }
                current = id
            } else {
                guard let current else {
                    return Wire.failure(.internalError, message: "replay lost its session")
                }
                arguments.insert(current, at: 0)
                let response = await dispatch(WireRequest(verb: step.verb, arguments: arguments, options: options).object)
                guard Wire.isOK(response) else {
                    return replayFailure(response, session: sessionID, step: executed + 1, verb: step.verb)
                }
            }
            executed += 1
        }

        if let current {
            _ = await snuff(WireRequest(verb: "snuff", arguments: [current]))
        }
        log.info("ash replay \(sessionID): \(executed) step(s)")
        return Wire.success([
            "applied": .bool(true),
            "source_session": .string(sessionID),
            "session": current.map(JSONValue.string) ?? .null,
            "replayed": .int(executed),
            "steps": .array(plan.map { .object($0.jsonObject) }),
        ])
    }

    func replayFailure(_ response: JSONObject, session: String, step: Int, verb: String) -> JSONObject {
        let fields: JSONObject = [
            "source_session": .string(session),
            "replay_step": .int(step),
            "replay_verb": .string(verb),
        ]
        if let error = Wire.error(from: response) {
            return Wire.failure(error, fields: fields)
        }
        return Wire.failure(.internalError, message: "replay step failed without an error", fields: fields)
    }
}
