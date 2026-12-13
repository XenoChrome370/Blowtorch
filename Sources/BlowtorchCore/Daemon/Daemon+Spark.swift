import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Spark — capped JavaScript evaluation.
extension Daemon {
    // MARK: - Spark

    func spark(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "spark") {
        case .failure(let response):
            return response
        case .found(let session):
            let expression = request.arguments.dropFirst().joined(separator: " ")
            guard !expression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return Wire.failure(
                    .badArguments,
                    message: "spark needs a JavaScript expression",
                    hint: "bt spark \(session.id) \"document.title\""
                )
            }
            let allowNet = request.options["allow_net"]?.boolValue ?? false
            let timeout = max(0.01, (request.options["timeout_ms"]?.doubleValue ?? 250) / 1000)
            let outcome = await session.spark(expression, allowNet: allowNet, timeout: timeout)

            ash.append([
                "event": .string("spark"),
                "session": .string(session.id),
                "nozzle": .string(session.nozzleName),
                "duration_ms": .int(outcome.durationMs),
                "allow_net": .bool(allowNet),
                "ok": .bool(!outcome.timedOut && outcome.type != "error"),
            ])

            var fields = outcome.jsonObject
            fields["session"] = .string(session.id)
            fields["source"] = .string("network")
            if outcome.timedOut {
                return Wire.failure(
                    .timeout,
                    message: outcome.error ?? "spark timed out",
                    hint: "raise --timeout or simplify the expression",
                    fields: fields
                )
            }
            if outcome.type == "error" {
                return Wire.failure(
                    .scriptError,
                    message: outcome.error ?? "the expression threw",
                    fields: fields
                )
            }
            return Wire.success(fields)
        }
    }
}
