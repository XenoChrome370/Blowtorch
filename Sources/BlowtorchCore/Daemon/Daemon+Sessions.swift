import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Ignite, snuff, ps — session lifecycle over the beam.
extension Daemon {
    // MARK: - Ignite / Snuff / Ps

    func ignite(_ request: WireRequest) async -> JSONObject {
        guard let raw = request.arguments.first ?? request.options["url"]?.stringValue else {
            return Wire.failure(.badArguments, message: "ignite needs a URL", hint: "bt ignite https://example.com")
        }
        guard let url = Self.normalizeURL(raw) else {
            return Wire.failure(
                .badArguments,
                message: "not an http(s) URL: \(raw)",
                hint: "bt ignite https://example.com"
            )
        }

        let defaults = configStore.config.verbs["ignite"] ?? [:]
        let privateBrowsing = request.options["private"]?.boolValue
            ?? defaults["private"]?.boolValue
            ?? false
        let blockAds = request.options["block_ads"]?.boolValue
            ?? defaults["block_ads"]?.boolValue
            ?? configStore.config.blockAds
        let timeoutSeconds = min(
            3600,
            max(1, (request.options["timeout_ms"]?.doubleValue ?? 30_000) / 1000)
        )

        let resolved: ResolvedNozzle
        do {
            resolved = try resolveNozzle(request, defaults: defaults)
        } catch {
            return Wire.failure(.badArguments, message: error.localizedDescription, hint: "bt nozzle list")
        }

        // Refractory: robots.txt, per-host politeness, and the download deny.
        let ignoreRobots = request.options["ignore_robots"]?.boolValue ?? false
        let allow = downloadAllow(request)
        if let failure = await refractoryFailure(
            url: url,
            userAgent: resolved.identity?.userAgent,
            allow: allow,
            ignoreRobots: ignoreRobots
        ) {
            return failure
        }

        let ceilings = TemperCeilings(
            rssBytes: request.options["rss_bytes"]?.intValue,
            cpuPercent: request.options["cpu_percent"]?.doubleValue,
            wallSeconds: request.options["wall_seconds"]?.doubleValue
        )
        let mock = mockHTML(for: url, request: request)

        await contentRules.prepare(blockAds: blockAds)
        let outcome = await sessions.ignite(
            url: url,
            privateBrowsing: privateBrowsing,
            blockAds: blockAds,
            contentRules: contentRules,
            preheat: configStore.config.preheat,
            timeout: timeoutSeconds,
            nozzle: resolved.identity,
            nozzleName: resolved.name,
            blue: resolved.blue,
            ceilings: ceilings,
            mockHTML: mock,
            diagnosticsHook: configStore.config.diagnosticsHook
        )

        var fields: JSONObject = [
            "session": .string(outcome.sessionID),
            "url": .string(outcome.url),
            "title": .string(outcome.title),
            "status": outcome.status.map(JSONValue.int) ?? .null,
            "engine": .string(SystemMetrics.webKitVersion()),
            "source": .string(mock == nil ? "network" : "mock"),
            "truncated": .bool(false),
            "total_blocks": .int(0),
            "timing": .object(outcome.timing.jsonObject()),
            "private": .bool(privateBrowsing),
            "nozzle": .string(resolved.name),
            "blue": .bool(resolved.blue),
            "mocked": .bool(mock != nil),
        ]

        if let failure = outcome.failure {
            let described: (ErrorCode, String, String?)
            switch failure {
            case .timeout:
                described = (
                    .timeout,
                    "navigation timed out after \(Int(timeoutSeconds))s",
                    "retry with --timeout \(Int(timeoutSeconds) * 2)s or a lighter page"
                )
            case .transport(let message):
                described = (.pageFailure, message, nil)
            case .http(let status):
                described = (
                    .pageFailure,
                    "HTTP \(status)",
                    "the server answered with an error status"
                )
            }
            log.error("ignite \(url.absoluteString) failed: \(described.1)")
            // A failed ignition owns nothing. Tear down the page it created so
            // it cannot linger in `bt ps` until the idle damper fires.
            if let torn = await sessions.snuffSettled(id: outcome.sessionID) {
                ash.append([
                    "event": .string("teardown"),
                    "verb": .string("ignite"),
                    "session": .string(outcome.sessionID),
                    "url": .string(outcome.url),
                    "reason": .string("failure"),
                    "rss_before": ProcessMemoryReading.jsonValue(torn.rssBefore),
                    "rss_after": ProcessMemoryReading.jsonValue(torn.rssAfter),
                ])
                log.info("tore down failed ignite \(outcome.sessionID)")
            }
            fields["failure"] = .string(String(describing: failure))
            fields["timing"] = .object(outcome.timing.jsonObject(unreachedAsNull: true))
            return Wire.failure(described.0, message: described.1, hint: described.2, fields: fields)
        }

        guard let session = sessions.session(id: outcome.sessionID) else {
            return Wire.failure(
                .internalError,
                message: "session \(outcome.sessionID) vanished before it could be read"
            )
        }
        await configureFlue(session, request: request, url: url)
        fields["timing"] = .object((session.lastTiming ?? outcome.timing).jsonObject())
        fields["flame"] = .object(session.flameTiming.jsonObject())

        // Report the same beam window `bt read` would: the extractor has
        // already run, so the block count and truncation are real.
        let document = await session.extractBeam()
        let beamURL = (session.webView.url ?? session.currentURL)?.absoluteString ?? outcome.url
        ember.store(document, url: beamURL, title: session.title, nozzle: session.nozzleName)
        if let window = try? document.window(cursor: nil, maxBlocks: configStore.config.readMaxBlocks) {
            fields["truncated"] = .bool(window.truncated)
            fields["total_blocks"] = .int(window.totalBlocks)
        }

        ash.append([
            "event": .string("navigate"),
            "verb": .string("ignite"),
            "session": .string(outcome.sessionID),
            "nozzle": .string(resolved.name),
            "url": .string(outcome.url),
            "status": outcome.status.map(JSONValue.int) ?? .null,
            "bytes": .int(responseBytes(session.lastResponseHeaders)),
            "text_ms": .int(outcome.timing.textMs),
        ])
        log.info("ignite \(url.absoluteString) -> \(outcome.sessionID) in \(outcome.timing.textMs)ms")
        return Wire.success(fields)
    }

    func snuff(_ request: WireRequest) async -> JSONObject {
        let dry = request.options["dry"]?.boolValue ?? false
        let all = request.options["all"]?.boolValue ?? false
        let confirmed = request.options["yes"]?.boolValue ?? false

        if all {
            if dry {
                // Nothing is torn down, so both samples describe the same idle
                // process; report one reading rather than implying a delta.
                let reading = SystemMetrics.memoryReading()
                var fields = SnuffSample.immediate(before: reading, after: reading).jsonFields
                fields.merge([
                    "applied": .bool(false),
                    "snuffed": .array(sessions.sessionIDs().map(JSONValue.string)),
                    "pages_surviving": .int(sessions.count),
                ]) { _, new in new }
                return Wire.success(fields)
            }
            if !confirmed {
                return Wire.failure(
                    .policyRefused,
                    message: "snuff --all is destructive and needs --yes",
                    hint: "bt snuff --all --yes"
                )
            }
            let outcome = await sessions.snuffAllSettled()
            var fields = outcome.jsonObject
            fields["applied"] = .bool(true)
            log.info("snuffed all sessions: \(outcome.sessionIDs.count)")
            return Wire.success(fields)
        }

        guard let id = request.arguments.first ?? request.options["session"]?.stringValue else {
            return Wire.failure(.badArguments, message: "snuff needs a session id", hint: "bt ps")
        }
        if dry {
            guard sessions.sessionIDs().contains(id) else {
                return Wire.failure(
                    .notFound,
                    message: "no session \(id)",
                    hint: "bt ps"
                )
            }
            let reading = SystemMetrics.memoryReading()
            var fields = SnuffSample.immediate(before: reading, after: reading).jsonFields
            fields.merge([
                "applied": .bool(false),
                "session": .string(id),
                "snuffed": .array([.string(id)]),
                "pages_surviving": .int(sessions.count),
            ]) { _, new in new }
            return Wire.success(fields)
        }
        guard let outcome = await sessions.snuffSettled(id: id) else {
            return Wire.failure(.notFound, message: "no session \(id)", hint: "bt ps")
        }
        var fields = outcome.jsonObject
        fields["applied"] = .bool(true)
        fields["session"] = .string(id)
        log.info("snuffed \(id); \(outcome.remaining) session(s) survive")
        return Wire.success(fields)
    }

    func listSessions() -> JSONObject {
        var fields = SystemMetrics.memoryReading().jsonFields
        fields.merge([
            "sessions": .array(sessions.summaries().map(JSONValue.object)),
            "count": .int(sessions.count),
        ]) { _, new in new }
        return Wire.success(fields)
    }
}
