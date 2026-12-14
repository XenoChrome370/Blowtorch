import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Read, outline, and find — the text surface an agent parses.
extension Daemon {
    // MARK: - Beam

    func read(_ request: WireRequest) async -> JSONObject {
        let maxBlocks = request.options["max"]?.intValue ?? configStore.config.readMaxBlocks
        let cursor = request.options["cursor"]?.stringValue
        let refresh = request.options["refresh"]?.boolValue ?? false

        guard let raw = request.arguments.first ?? request.options["session"]?.stringValue else {
            return Wire.failure(.badArguments, message: "read needs a session id or URL", hint: "bt ps")
        }

        if let session = sessions.session(id: raw) {
            let document = await session.extractBeam()
            let url = (session.webView.url ?? session.currentURL)?.absoluteString ?? ""
            // Cache the complete page even when the caller asked for one grep
            // window; a filtered document must never replace the ember entry.
            ember.store(document, url: url, title: session.title, nozzle: session.nozzleName)
            var response = beamResponse(
                document: filtered(document, grep: request.options["grep"]?.stringValue),
                session: session.id,
                url: url,
                title: session.title,
                cursor: cursor,
                maxBlocks: maxBlocks,
                source: "network"
            )
            if let block = session.lastActionBlock { response["last_action_block"] = .string(block) }
            return response
        }

        guard let url = Self.normalizeURL(raw) else {
            return Wire.failure(.notFound, message: "no session \(raw)", hint: "bt ps, or pass a URL")
        }

        if !refresh, let cached = ember.entry(forURL: url.absoluteString) {
            return beamResponse(
                document: filtered(cached.document, grep: request.options["grep"]?.stringValue),
                session: nil,
                url: cached.url,
                title: cached.title,
                cursor: cursor,
                maxBlocks: maxBlocks,
                source: "ember"
            )
        }

        // A URL with no ember entry opens a session, reads it, and leaves it
        // alive so the agent can continue with actions.
        let resolved: ResolvedNozzle
        do {
            resolved = try resolveNozzle(request, defaults: configStore.config.verbs["ignite"] ?? [:])
        } catch {
            return Wire.failure(.badArguments, message: error.localizedDescription, hint: "bt nozzle list")
        }
        if let failure = await refractoryFailure(
            url: url,
            userAgent: resolved.identity?.userAgent,
            allow: downloadAllow(request),
            ignoreRobots: request.options["ignore_robots"]?.boolValue ?? false
        ) {
            return failure
        }
        await contentRules.prepare(blockAds: configStore.config.blockAds)
        let timeout = min(3600, max(1, (request.options["timeout_ms"]?.doubleValue ?? 30_000) / 1000))
        let outcome = await sessions.ignite(
            url: url,
            privateBrowsing: false,
            blockAds: configStore.config.blockAds,
            contentRules: contentRules,
            preheat: configStore.config.preheat,
            timeout: timeout,
            nozzle: resolved.identity,
            nozzleName: resolved.name,
            blue: resolved.blue,
            diagnosticsHook: configStore.config.diagnosticsHook
        )
        if let failure = outcome.failure {
            // A URL read that could not load owns nothing. Tear the page down
            // before returning so it cannot linger in `bt ps`.
            if let torn = await sessions.snuffSettled(id: outcome.sessionID) {
                ash.append([
                    "event": .string("teardown"),
                    "verb": .string("read"),
                    "session": .string(outcome.sessionID),
                    "url": .string(outcome.url),
                    "reason": .string("failure"),
                    "rss_before": ProcessMemoryReading.jsonValue(torn.rssBefore),
                    "rss_after": ProcessMemoryReading.jsonValue(torn.rssAfter),
                ])
            }
            return failureResponse(failure, timeoutSeconds: timeout)
        }
        guard let session = sessions.session(id: outcome.sessionID) else {
            return Wire.failure(.internalError, message: "new session \(outcome.sessionID) vanished")
        }
        let full = await session.extractBeam()
        ember.store(full, url: outcome.url, title: outcome.title, nozzle: session.nozzleName)
        return beamResponse(
            document: filtered(full, grep: request.options["grep"]?.stringValue),
            session: session.id,
            url: outcome.url,
            title: outcome.title,
            cursor: cursor,
            maxBlocks: maxBlocks,
            source: "network"
        )
    }

    func filtered(_ document: BeamDocument, grep: String?) -> BeamDocument {
        guard let grep, !grep.isEmpty else { return document }
        return BeamDocument(
            blocks: document.blocks.filter { matches($0, grep) },
            contentHash: document.contentHash,
            html: document.html,
            forms: document.forms
        )
    }

    func beamResponse(
        document: BeamDocument,
        session: String?,
        url: String,
        title: String,
        cursor: String?,
        maxBlocks: Int,
        source: String
    ) -> JSONObject {
        do {
            let window = try document.window(cursor: cursor, maxBlocks: maxBlocks)
            var fields = window.jsonFields
            fields["session"] = session.map(JSONValue.string) ?? .null
            fields["url"] = .string(url)
            fields["title"] = .string(title)
            fields["source"] = .string(source)
            return Wire.success(fields)
        } catch BeamError.unknownCursor(let block) {
            return Wire.failure(.blockNotFound, message: "no block \(block)", hint: "omit --cursor to start over")
        } catch {
            return Wire.failure(.internalError, message: error.localizedDescription)
        }
    }

    func outline(_ request: WireRequest) async -> JSONObject {
        let maxBlocks = request.options["max"]?.intValue ?? configStore.config.readMaxBlocks
        let cursor = request.options["cursor"]?.stringValue
        switch requireSession(request, verb: "outline") {
        case .failure(let response):
            return response
        case .found(let session):
            let full = await session.extractBeam()
            let url = (session.webView.url ?? session.currentURL)?.absoluteString ?? ""
            ember.store(full, url: url, title: session.title, nozzle: session.nozzleName)
            let document = filtered(full, grep: request.options["grep"]?.stringValue)
            do {
                let window = try document.outlineWindow(cursor: cursor, maxBlocks: maxBlocks)
                var fields = window.jsonFields
                fields["session"] = .string(session.id)
                fields["url"] = .string(url)
                fields["title"] = .string(session.title)
                fields["source"] = .string("network")
                fields["text"] = .string(window.outline.joined(separator: "\n"))
                if let block = session.lastActionBlock { fields["last_action_block"] = .string(block) }
                return Wire.success(fields)
            } catch BeamError.unknownCursor(let block) {
                return Wire.failure(.blockNotFound, message: "no block \(block)", hint: "omit --cursor to start over")
            } catch {
                return Wire.failure(.internalError, message: error.localizedDescription)
            }
        }
    }

    func find(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "find") {
        case .failure(let response):
            return response
        case .found(let session):
            let query = request.arguments.dropFirst().joined(separator: " ")
            guard !query.isEmpty else {
                return Wire.failure(.badArguments, message: "find needs text", hint: "bt find \(session.id) refund")
            }
            let regex = request.options["regex"]?.boolValue ?? false
            let maxMatches = request.options["max"]?.intValue ?? 50
            let cursor = request.options["cursor"]?.stringValue
            let document = await session.extractBeam()
            do {
                let result = try document.find(query: query, regex: regex, cursor: cursor, maxMatches: maxMatches)
                var fields = result.jsonFields
                fields["session"] = .string(session.id)
                fields["url"] = .string((session.webView.url ?? session.currentURL)?.absoluteString ?? "")
                fields["title"] = .string(session.title)
                fields["source"] = .string("network")
                return Wire.success(fields)
            } catch BeamError.badPattern(let pattern) {
                return Wire.failure(.badArguments, message: "invalid regular expression: \(pattern)", hint: "omit --regex for a literal match")
            } catch BeamError.unknownCursor(let block) {
                return Wire.failure(.blockNotFound, message: "no block \(block)", hint: "omit --cursor to start over")
            } catch {
                return Wire.failure(.internalError, message: error.localizedDescription)
            }
        }
    }
}
