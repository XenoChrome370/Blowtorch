import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Multi-URL research with controlled concurrency, provenance, and dedupe.
/// URL discovery is the caller's job; this only opens explicit URLs.
extension Daemon {
    func collect(_ request: WireRequest) async -> JSONObject {
        var raw: [String] = request.arguments
        raw += request.options["urls"]?.arrayValue?.compactMap(\.stringValue) ?? []
        var urls: [URL] = []
        var seen: Set<String> = []
        for item in raw {
            guard let url = Self.normalizeURL(item) else {
                return Wire.failure(
                    .badArguments,
                    message: "not an http(s) URL: \(item)",
                    hint: "pass explicit URLs: bt collect https://a.example https://b.example"
                )
            }
            if seen.insert(url.absoluteString).inserted { urls.append(url) }
        }
        guard !urls.isEmpty else {
            return Wire.failure(
                .badArguments,
                message: "collect needs at least one URL",
                hint: "bt collect https://example.com --from urls.txt"
            )
        }
        guard urls.count <= 32 else {
            return Wire.failure(
                .badArguments,
                message: "collect accepts at most 32 URLs per run",
                hint: "split the list into smaller batches"
            )
        }

        let configured = configStore.config.maxConcurrency
        let requested = request.options["concurrency"]?.intValue ?? configured
        let concurrency = min(8, max(1, min(requested, max(1, configured))))
        let maxBlocks = min(2000, max(1, request.options["max_blocks"]?.intValue ?? 500))
        let maxChars = min(1_000_000, max(1_000, request.options["max_chars"]?.intValue ?? 200_000))
        let keep = request.options["keep"]?.boolValue ?? false
        let timeout = min(120, max(1, (request.options["timeout_ms"]?.doubleValue ?? 30_000) / 1000))
        let ceilings = TemperCeilings(
            rssBytes: request.options["rss_bytes"]?.intValue,
            cpuPercent: request.options["cpu_percent"]?.doubleValue,
            wallSeconds: request.options["wall_seconds"]?.doubleValue
        )

        let resolved: ResolvedNozzle
        do {
            resolved = try resolveNozzle(request, defaults: configStore.config.verbs["ignite"] ?? [:])
        } catch {
            return Wire.failure(.badArguments, message: error.localizedDescription, hint: "bt nozzle list")
        }

        await contentRules.prepare(blockAds: configStore.config.blockAds)
        let started = Date()

        var pages: [CollectedPage] = []
        await withTaskGroup(of: CollectedPage.self) { group in
            var iterator = urls.makeIterator()
            var inFlight = 0
            let initial = min(concurrency, urls.count)
            for _ in 0..<initial {
                guard let url = iterator.next() else { break }
                inFlight += 1
                group.addTask { [self] in
                    await collectPage(
                        url: url,
                        request: request,
                        resolved: resolved,
                        ceilings: ceilings,
                        timeout: timeout,
                        maxBlocks: maxBlocks,
                        maxChars: maxChars,
                        keep: keep
                    )
                }
            }
            while inFlight > 0, let page = await group.next() {
                pages.append(page)
                inFlight -= 1
                if let url = iterator.next() {
                    inFlight += 1
                    group.addTask { [self] in
                        await collectPage(
                            url: url,
                            request: request,
                            resolved: resolved,
                            ceilings: ceilings,
                            timeout: timeout,
                            maxBlocks: maxBlocks,
                            maxChars: maxChars,
                            keep: keep
                        )
                    }
                }
            }
        }

        // Restore the caller's order so the report is deterministic regardless
        // of which page finished first.
        let order = Dictionary(uniqueKeysWithValues: urls.enumerated().map { ($1.absoluteString, $0) })
        pages.sort { (order[$0.url] ?? 0) < (order[$1.url] ?? 0) }

        var deduplicator = CollectionDeduplicator()
        for index in pages.indices {
            deduplicator.mark(&pages[index])
        }

        let report = CollectionReport(
            pages: pages,
            elapsedMs: Int(Date().timeIntervalSince(started) * 1000),
            concurrency: concurrency
        )
        ash.append([
            "event": .string("collect"),
            "pages": .int(report.pages.count),
            "ok": .int(report.results.count),
            "duplicates": .int(report.duplicates.count),
            "failures": .int(report.failures.count),
            "concurrency": .int(concurrency),
            "elapsed_ms": .int(report.elapsedMs),
        ])

        if report.results.isEmpty {
            return Wire.failure(
                .pageFailure,
                message: "every page failed",
                hint: "inspect failures, or run one URL with bt ignite",
                fields: report.jsonObject
            )
        }
        return Wire.success(report.jsonObject)
    }

    private func collectPage(
        url: URL,
        request: WireRequest,
        resolved: ResolvedNozzle,
        ceilings: TemperCeilings,
        timeout: TimeInterval,
        maxBlocks: Int,
        maxChars: Int,
        keep: Bool
    ) async -> CollectedPage {
        let started = Date()
        let ignoreRobots = request.options["ignore_robots"]?.boolValue ?? false
        if let failure = await refractoryFailure(
            url: url,
            userAgent: resolved.identity?.userAgent,
            allow: downloadAllow(request),
            ignoreRobots: ignoreRobots
        ) {
            let error = Wire.error(from: failure)
            return CollectedPage(
                url: url.absoluteString,
                status: "error",
                errorCode: error?.code.rawValue ?? ErrorCode.pageFailure.rawValue,
                errorMessage: error?.message ?? "request refused",
                elapsedMs: Int(Date().timeIntervalSince(started) * 1000)
            )
        }

        let mock = mockHTML(for: url, request: request)
        let outcome = await sessions.ignite(
            url: url,
            privateBrowsing: request.options["private"]?.boolValue ?? false,
            blockAds: configStore.config.blockAds,
            contentRules: contentRules,
            preheat: false,
            timeout: timeout,
            nozzle: resolved.identity,
            nozzleName: resolved.name,
            blue: resolved.blue,
            ceilings: ceilings,
            mockHTML: mock,
            diagnosticsHook: configStore.config.diagnosticsHook
        )

        if let failure = outcome.failure {
            _ = sessions.snuff(id: outcome.sessionID)
            let described: (String, String)
            switch failure {
            case .timeout: described = (ErrorCode.timeout.rawValue, "navigation timed out")
            case .transport(let message): described = (ErrorCode.pageFailure.rawValue, message)
            case .http(let status): described = (ErrorCode.pageFailure.rawValue, "HTTP \(status)")
            }
            return CollectedPage(
                url: url.absoluteString,
                finalURL: outcome.url,
                status: "error",
                title: outcome.title,
                httpStatus: outcome.status,
                errorCode: described.0,
                errorMessage: described.1,
                elapsedMs: Int(Date().timeIntervalSince(started) * 1000)
            )
        }

        guard let session = sessions.session(id: outcome.sessionID) else {
            return CollectedPage(
                url: url.absoluteString,
                status: "error",
                errorCode: ErrorCode.internalError.rawValue,
                errorMessage: "the session vanished",
                elapsedMs: Int(Date().timeIntervalSince(started) * 1000)
            )
        }
        await configureFlue(session, request: request, url: url)
        let document = await session.extractBeam()
        let (text, textTruncated) = CollectionText.text(from: document.blocks, maxChars: maxChars)
        let blocks = Array(document.blocks.prefix(maxBlocks))
        let truncated = textTruncated || blocks.count < document.blocks.count
        let finalURL = (session.webView.url ?? url).absoluteString
        let title = session.title
        let status = outcome.status
        let sessionID = session.id
        if !keep {
            _ = sessions.snuff(id: sessionID)
        }
        return CollectedPage(
            url: url.absoluteString,
            finalURL: finalURL,
            status: "ok",
            title: title,
            httpStatus: status,
            contentHash: document.contentHash,
            text: text,
            blocks: blocks,
            truncated: truncated,
            elapsedMs: Int(Date().timeIntervalSince(started) * 1000),
            session: keep ? sessionID : nil,
            kept: keep
        )
    }
}
