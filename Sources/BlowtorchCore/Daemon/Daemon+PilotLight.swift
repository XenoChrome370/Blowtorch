import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Damper, ember, preheat — the idle/warm-cache layer.
extension Daemon {
    // MARK: - Pilot light

    func damper(_ request: WireRequest, idleSince: Date) -> JSONObject {
        var applied = false
        if let seconds = request.options["seconds"]?.doubleValue {
            guard seconds > 0 else {
                return Wire.failure(.badArguments, message: "damper needs a positive duration")
            }
            do {
                _ = try configStore.set(.double(seconds), for: "damper_seconds")
                applied = true
                log.info("damper set to \(Int(seconds))s")
            } catch {
                return Wire.failure(.badArguments, message: error.localizedDescription)
            }
        }

        let window = configStore.config.damperSeconds
        let idle = max(0, Date().timeIntervalSince(idleSince))
        var fields = SystemMetrics.memoryReading().jsonFields
        fields.merge([
            "damper_seconds": .double(window),
            "idle_seconds": .double(idle),
            "fires_in_seconds": .double(max(0, window - idle)),
            "rss_ceiling_bytes": .int(configStore.config.rssCeilingBytes),
            "idle_rss_bytes": fields["rss_bytes"] ?? .null,
            "session_count": .int(sessions.count),
            "sessions": .array(sessions.summaries().map(JSONValue.object)),
            "would_drop": .array(sessions.sessionIDs().map(JSONValue.string)),
            "ember_entries": .int(ember.count),
            "ember_bytes": .int(ember.totalBytes),
        ]) { _, new in new }
        if applied { fields["applied"] = .bool(true) }
        return Wire.success(fields)
    }

    func emberCommand(_ request: WireRequest) -> JSONObject {
        let action = request.arguments.first ?? "list"
        switch action {
        case "list":
            let entries = ember.list()
            return Wire.success([
                "entries": .array(entries.map { .object($0.jsonObject) }),
                "count": .int(entries.count),
                "bytes": .int(ember.totalBytes),
                "max_bytes": .int(ember.maxBytes),
                "max_count": .int(ember.maxCount),
            ])
        case "drop":
            if request.options["all"]?.boolValue ?? false {
                let dropped = ember.dropAll()
                return Wire.success(["dropped": .int(dropped), "all": .bool(true)])
            }
            guard let raw = request.arguments.dropFirst().first else {
                return Wire.failure(.badArguments, message: "ember drop needs a URL or --all", hint: "bt ember drop https://example.com")
            }
            let key = Self.normalizeURL(raw)?.absoluteString ?? raw
            guard ember.drop(url: key) else {
                return Wire.failure(.notFound, message: "no ember entry for \(raw)")
            }
            return Wire.success(["dropped": .int(1), "url": .string(key), "all": .bool(false)])
        default:
            return Wire.failure(.badArguments, message: "unknown ember action '\(action)'", hint: "bt ember list|drop")
        }
    }

    func preheat(_ request: WireRequest) -> JSONObject {
        guard let raw = request.arguments.first, let url = Self.normalizeURL(raw) else {
            return Wire.failure(.badArguments, message: "preheat needs an http(s) URL", hint: "bt preheat https://example.com")
        }
        let enabled = configStore.config.preheat
        NavigationPreheat.shared.expect(url, enabled: enabled)
        return Wire.success([
            "url": .string(url.absoluteString),
            "host": .string(url.host ?? ""),
            "enabled": .bool(enabled),
            "warmed": .bool(enabled),
        ])
    }
}
