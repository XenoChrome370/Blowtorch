import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Assay, calibrate, and tune — health and configuration verbs.
extension Daemon {
    // MARK: - Assay / Calibrate

    func assay() async -> JSONObject {
        await contentRules.prepare(blockAds: configStore.config.blockAds)

        var checks: [JSONObject] = []

        let socket = socketFacts()
        checks.append(check(
            name: "socket",
            pass: (socket["exists"]?.boolValue ?? false)
                && (socket["permissions"]?.stringValue == "0600")
                && (socket["owner_ok"]?.boolValue ?? false),
            detail: "socket exists, owned by this uid, mode 0600",
            value: socket["permissions"]
        ))

        let configValid = !configStore.hasLoadError
        checks.append(check(
            name: "config",
            pass: configValid,
            detail: configStore.lastLoadError ?? "config parsed",
            value: .string(paths.config.path)
        ))

        let blocklistReady = contentRules.isReady && contentRules.state != .unavailable
        checks.append(check(
            name: "blocklist",
            pass: blocklistReady,
            detail: contentRules.lastError ?? contentRules.state.rawValue,
            value: .string(contentRules.state.rawValue)
        ))

        let engine = SystemMetrics.webKitVersion()
        checks.append(check(
            name: "engine",
            pass: engine != "WebKit unknown",
            detail: engine
        ))

        let healthy = checks.allSatisfy { $0["pass"]?.boolValue ?? false }

        var daemonMemory = SystemMetrics.memoryReading().jsonFields
        daemonMemory.merge([
            "state": .string("running"),
            "pid": .int(Int(getpid())),
            "uptime_seconds": .double(max(0, Date().timeIntervalSince(startedAt))),
            "version": .string(BlowtorchVersion.current),
        ]) { _, new in new }
        var report: JSONObject = [
            "healthy": .bool(healthy),
            "daemon": .object(daemonMemory),
            "socket": .object(socket),
            "engine": .object(["webkit": .string(engine)]),
            "blocklist": .object([
                "state": .string(contentRules.state.rawValue),
                "ready": .bool(contentRules.isReady),
                "error": contentRules.lastError.map(JSONValue.string) ?? .null,
            ]),
            "config": .object([
                "path": .string(paths.config.path),
                "valid": .bool(configValid),
                "error": configStore.lastLoadError.map(JSONValue.string) ?? .null,
            ]),
            "sessions": .object([
                "count": .int(sessions.count),
                "ids": .array(sessions.sessionIDs().map(JSONValue.string)),
            ]),
            "errors": .array(log.recentErrors().map(JSONValue.string)),
            "checks": .array(checks.map(JSONValue.object)),
        ]

        if !healthy {
            report["hint"] = .string("bt assay --format human")
            return Wire.failure(
                .assayFailed,
                message: "assay found failing checks",
                hint: "inspect `checks` or run bt logs",
                fields: report
            )
        }
        return Wire.success(report)
    }

    func calibrate() async -> JSONObject {
        await contentRules.prepare(blockAds: configStore.config.blockAds)
        let memoryReading = SystemMetrics.memoryReading()
        let idleRSS = memoryReading.rssBytes
        let resident = SystemMetrics.executableSizeBytes()
        let socket = socketFacts()

        var checks: [JSONObject] = []
        checks.append(idleRssCheck(idleRSS))
        checks.append(residentBinaryCheck(resident))
        checks.append(check(
            name: "socket_permissions",
            pass: socket["permissions"]?.stringValue == "0600",
            detail: "socket mode must be 0600",
            value: socket["permissions"]
        ))
        checks.append(check(
            name: "blocklist",
            pass: contentRules.isReady && contentRules.state != .unavailable,
            detail: contentRules.state.rawValue,
            value: .string(contentRules.state.rawValue)
        ))

        var measured = memoryReading.jsonFields
        measured.merge([
            "idle_rss_bytes": ProcessMemoryReading.jsonValue(idleRSS),
            "resident_bytes": .int(resident),
            "socket_permissions": socket["permissions"] ?? .null,
            "blocklist": .string(contentRules.state.rawValue),
        ]) { _, new in new }
        if let warm = sessions.newestTextMs {
            measured["warm_open_ms"] = .int(warm)
            checks.append(check(
                name: "warm_open",
                pass: warm <= 400,
                detail: "warm page open must reach text in 400 ms",
                value: .int(warm),
                budget: .int(400)
            ))
        }

        let pass = checks.allSatisfy { $0["pass"]?.boolValue ?? false }
        return Wire.success([
            "pass": .bool(pass),
            "checks": .array(checks.map(JSONValue.object)),
            "measured": .object(measured),
        ])
    }

    /// A size measurement that came back as zero means the reading failed, not
    /// that the value fits every budget. Report that as a failed check with a
    /// hint instead of letting it pass vacuously.
    func idleRssCheck(_ idleRSS: Int?) -> JSONObject {
        let budget = 20 * 1024 * 1024
        let pass = idleRSS.map { $0 <= budget } ?? false
        return check(
            name: "idle_rss",
            pass: pass,
            detail: idleRSS != nil
                ? "idle daemon RSS must stay under 20 MB"
                : "could not measure the daemon's RSS",
            value: ProcessMemoryReading.jsonValue(idleRSS),
            budget: .int(budget)
        )
    }

    func residentBinaryCheck(_ resident: Int) -> JSONObject {
        let budget = 8 * 1024 * 1024
        let measured = resident > 0
        return check(
            name: "resident_binary",
            pass: measured && resident <= budget,
            detail: measured
                ? "resident binary must stay under 8 MB"
                : "could not measure the resident binary (got 0 bytes); check the executable path",
            value: .int(resident),
            budget: .int(budget)
        )
    }

    // MARK: - Tune

    func tune(_ request: WireRequest) -> JSONObject {
        guard let action = request.arguments.first else {
            return Wire.failure(
                .badArguments,
                message: "tune needs get, set, list, or reset",
                hint: "bt tune list"
            )
        }

        do {
            switch action {
            case "list":
                return Wire.success([
                    "path": .string(paths.config.path),
                    "config": .object(configStore.config.jsonObject),
                ])
            case "get":
                guard request.arguments.count >= 2 else {
                    return Wire.failure(.badArguments, message: "tune get needs a key", hint: "bt tune list")
                }
                let key = request.arguments[1]
                return Wire.success([
                    "key": .string(key),
                    "value": try configStore.config.value(for: key),
                ])
            case "set":
                guard request.arguments.count >= 3 || request.options["value"] != nil else {
                    return Wire.failure(
                        .badArguments,
                        message: "tune set needs a key and value",
                        hint: "bt tune set damper_seconds 900"
                    )
                }
                let key = request.arguments.count >= 2 ? request.arguments[1] : ""
                let raw: String
                if request.arguments.count >= 3 {
                    raw = request.arguments[2...].joined(separator: " ")
                } else {
                    raw = request.options["value"]?.stringValue ?? ""
                }
                let value = ConfigValueParser.parse(raw)
                let applied = try configStore.set(value, for: key)
                log.info("tune set \(key)")
                return Wire.success([
                    "applied": .bool(true),
                    "key": .string(key),
                    "value": applied,
                    "path": .string(paths.config.path),
                ])
            case "reset":
                try configStore.reset()
                log.info("tune reset")
                return Wire.success([
                    "applied": .bool(true),
                    "config": .object(configStore.config.jsonObject),
                    "path": .string(paths.config.path),
                ])
            default:
                return Wire.failure(
                    .badArguments,
                    message: "unknown tune action '\(action)'",
                    hint: "bt tune get|set|list|reset"
                )
            }
        } catch let error as ConfigError {
            return Wire.failure(
                .badArguments,
                message: error.localizedDescription,
                hint: "bt tune list"
            )
        } catch {
            return Wire.failure(.internalError, message: error.localizedDescription)
        }
    }
}
