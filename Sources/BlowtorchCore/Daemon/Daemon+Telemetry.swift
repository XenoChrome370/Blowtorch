import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Gauge, fetch, and flame — thermal state, downloads, timings.
extension Daemon {
    // MARK: - Gauge / Fetch / Flame

    func gauge() -> JSONObject {
        let summaries = sessions.summaries()
        let memoryReading = SystemMetrics.memoryReading()
        var wouldRefuse: [JSONObject] = []
        for session in sessions.allSessions where !session.ceilings.isEmpty {
            if let ceiling = session.ceilings.rssBytes,
               let rss = memoryReading.rssBytes,
               rss > ceiling
            {
                wouldRefuse.append([
                    "session": .string(session.id),
                    "metric": .string("rss"),
                    "value": .int(rss),
                    "ceiling": .int(ceiling),
                ])
            }
        }
        var fields = memoryReading.jsonFields
        fields.merge([
            "sessions": .array(summaries.map { .object($0) }),
            "session_count": .int(sessions.count),
            "queue": .object([
                "active": .int(requestQueue.activeCount),
                "depth": .int(requestQueue.depth),
                "limit": .int(requestQueue.limit),
            ]),
            "ember_bytes": .int(ember.totalBytes),
            "ember_entries": .int(ember.count),
            "host_rate_ms": .double(configStore.config.hostRateMs),
            "max_concurrency": .int(configStore.config.maxConcurrency),
            "quenched": .int(quench.list().count),
            "rss_measurement_status": .string(
                memoryReading.rssBytes == nil ? "unavailable" : "available"
            ),
            "temper": .object([
                "defaults": .object([
                    "rss_bytes": .int(configStore.config.temperRssBytes),
                    "cpu_percent": .double(configStore.config.temperCpuPercent),
                    "wall_seconds": .double(configStore.config.temperWallSeconds),
                ]),
                "would_refuse": .array(wouldRefuse.map { .object($0) }),
            ]),
        ]) { _, new in new }
        return Wire.success(fields)
    }

    func fetchCommand(_ request: WireRequest) async -> JSONObject {
        guard let raw = request.arguments.first ?? request.options["url"]?.stringValue else {
            return Wire.failure(
                .badArguments,
                message: "fetch needs a URL",
                hint: "bt fetch https://example.com/file.zip --to ./file.zip"
            )
        }
        guard let url = Self.normalizeURL(raw) else {
            return Wire.failure(.badArguments, message: "not an http(s) URL: \(raw)")
        }
        guard let destination = request.options["to"]?.stringValue, !destination.isEmpty else {
            return Wire.failure(.badArguments, message: "fetch needs --to <path>")
        }
        let target = URL(fileURLWithPath: destination)
        let force = request.options["force"]?.boolValue ?? false
        if FileManager.default.fileExists(atPath: target.path), !force {
            return Wire.failure(.policyRefused, message: "refusing to overwrite \(target.path)", hint: "pass --force")
        }

        let resolved: ResolvedNozzle
        do {
            resolved = try resolveNozzle(request, defaults: configStore.config.verbs["fetch"] ?? [:])
        } catch {
            return Wire.failure(.badArguments, message: error.localizedDescription)
        }

        let store = PageConfiguration.dataStore(
            privateBrowsing: false,
            nozzle: resolved.identity,
            blue: resolved.blue
        )
        let cookies = await CookieJar.all(in: store)
        var urlRequest = URLRequest(url: url)
        urlRequest.timeoutInterval = max(1, (request.options["timeout_ms"]?.doubleValue ?? 30_000) / 1000)
        if let agent = resolved.identity?.userAgent {
            urlRequest.setValue(agent, forHTTPHeaderField: "User-Agent")
        }
        if let header = CookieJar.cookieHeader(for: url, cookies: cookies) {
            urlRequest.setValue(header, forHTTPHeaderField: "Cookie")
        }
        for (name, value) in flueHeaders(request) {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }

        do {
            // Stream the response to a temporary file. Buffering the whole body
            // in the daemon would make one large fetch an out-of-memory risk for
            // every live session. The destination is replaced only after the
            // complete file is on disk.
            let (downloaded, response) = try await URLSession.shared.download(for: urlRequest)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let manager = FileManager.default
            let parent = target.deletingLastPathComponent()
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)
            let temp = parent.appendingPathComponent(".bt-fetch-\(UUID().uuidString)")
            defer { try? manager.removeItem(at: temp) }
            try manager.copyItem(at: downloaded, to: temp)
            try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
            guard let attributes = try? manager.attributesOfItem(atPath: temp.path),
                  let size = attributes[.size] as? NSNumber,
                  let sha = ContentHash.hex(fileAt: temp)
            else {
                return Wire.failure(.internalError, message: "could not read the downloaded file")
            }
            if force, manager.fileExists(atPath: target.path) {
                _ = try manager.replaceItemAt(target, withItemAt: temp)
            } else {
                try manager.moveItem(at: temp, to: target)
            }
            let bytes = size.intValue
            ash.append([
                "event": .string("fetch"),
                "nozzle": .string(resolved.name),
                "url": .string(url.absoluteString),
                "path": .string(target.path),
                "sha256": .string(sha),
                "bytes": .int(bytes),
                "status": .int(status),
            ])
            log.info("fetch \(url.absoluteString) -> \(target.path) (\(bytes) bytes)")
            return Wire.success([
                "url": .string(url.absoluteString),
                "path": .string(target.path),
                "bytes": .int(bytes),
                "sha256": .string(sha),
                "status": .int(status),
                "nozzle": .string(resolved.name),
            ])
        } catch {
            return Wire.failure(.pageFailure, message: "fetch failed: \(error.localizedDescription)")
        }
    }

    func flame(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "flame") {
        case .failure(let response):
            return response
        case .found(let session):
            if request.options["recheck"]?.boolValue == true,
               let url = session.webView.url ?? session.currentURL
            {
                session.recordNetworkTiming(await TimingProbe.measure(url))
            }
            return Wire.success([
                "session": .string(session.id),
                "url": .string((session.webView.url ?? session.currentURL)?.absoluteString ?? ""),
                "title": .string(session.title),
                "timing": .object(session.flameTiming.jsonObject(unreachedAsNull: session.lastFailure != nil)),
            ])
        }
    }
}
