import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Quench and thaw — freezing a session to disk.
extension Daemon {
    // MARK: - Quench / Thaw

    func quenchCommand(_ request: WireRequest) async -> JSONObject {
        let action = request.arguments.first ?? ""
        if action == "list" {
            let summaries = quench.list()
            return Wire.success([
                "quenched": .array(summaries.map { .object($0.jsonObject) }),
                "count": .int(summaries.count),
                "path": .string(paths.quenchedDirectory.path),
            ])
        }
        if action == "drop" || request.options["drop"]?.boolValue == true {
            let name = request.arguments.count >= 2
                ? request.arguments[1]
                : (request.options["name"]?.stringValue ?? "")
            guard !name.isEmpty else {
                return Wire.failure(.badArguments, message: "quench drop needs a name", hint: "bt quench list")
            }
            let dry = request.options["dry"]?.boolValue ?? false
            if !dry, request.options["yes"]?.boolValue != true {
                return Wire.failure(
                    .policyRefused,
                    message: "quench drop is destructive and needs --yes",
                    hint: "bt quench drop \(name) --yes"
                )
            }
            let exists = quench.exists(name)
            if !dry { _ = quench.drop(name) }
            return Wire.success([
                "applied": .bool(!dry),
                "name": .string(name),
                "removed": .bool(exists),
                "dry": .bool(dry),
            ])
        }

        switch requireSession(request, verb: "quench") {
        case .failure(let response):
            return response
        case .found(let session):
            guard !session.blue else {
                return Wire.failure(
                    .policyRefused,
                    message: "a blue-flame session cannot be quenched",
                    hint: "blue flame leaves no trace by design"
                )
            }
            let name = request.options["as"]?.stringValue ?? session.id
            let capture = await session.captureQuench()
            let history = session.historySnapshot()
            let snapshot = QuenchSnapshot(
                name: name,
                session: session.id,
                url: (session.webView.url ?? session.currentURL)?.absoluteString ?? "",
                title: session.title,
                html: capture.html,
                controls: capture.controls,
                scrollX: capture.scrollX,
                scrollY: capture.scrollY,
                history: history.urls,
                historyIndex: history.index,
                nozzle: session.nozzleName,
                blue: session.blue
            )
            do {
                let file = try quench.save(snapshot)
                let keep = request.options["keep"]?.boolValue ?? false
                if !keep { _ = sessions.snuff(id: session.id) }
                ash.append([
                    "event": .string("quench"),
                    "session": .string(session.id),
                    "name": .string(name),
                    "url": .string(snapshot.url),
                ])
                return Wire.success([
                    "applied": .bool(true),
                    "name": .string(name),
                    "session": .string(session.id),
                    "path": .string(file.path),
                    "url": .string(snapshot.url),
                    "title": .string(snapshot.title),
                    "controls": .int(snapshot.controls.count),
                    "history": .int(snapshot.history.count),
                    "kept": .bool(keep),
                ])
            } catch {
                return Wire.failure(.internalError, message: error.localizedDescription)
            }
        }
    }

    func thaw(_ request: WireRequest) async -> JSONObject {
        guard let name = request.arguments.first ?? request.options["name"]?.stringValue else {
            return Wire.failure(.badArguments, message: "thaw needs a quench name", hint: "bt quench list")
        }
        guard let snapshot = quench.load(name) else {
            return Wire.failure(.notFound, message: "no quench named '\(name)'", hint: "bt quench list")
        }
        guard !snapshot.blue else {
            return Wire.failure(.policyRefused, message: "a blue-flame snapshot cannot be thawed")
        }
        guard let url = Self.normalizeURL(snapshot.url) else {
            return Wire.failure(.quenchInvalid, message: "the snapshot has no usable URL")
        }

        let nozzleName = request.options["nozzle"]?.stringValue ?? snapshot.nozzle
        let resolved: ResolvedNozzle
        do {
            resolved = try resolveNozzle(
                WireRequest(verb: "thaw", arguments: [], options: ["nozzle": .string(nozzleName)]),
                defaults: [:]
            )
        } catch {
            return Wire.failure(.badArguments, message: error.localizedDescription)
        }

        // A thaw restores from disk; it never touches the network.
        let network: NetworkTiming? = nil
        await contentRules.prepare(blockAds: configStore.config.blockAds)
        let outcome = await sessions.ignite(
            url: url,
            privateBrowsing: false,
            blockAds: configStore.config.blockAds,
            contentRules: contentRules,
            preheat: false,
            timeout: 20,
            nozzle: resolved.identity,
            nozzleName: resolved.name,
            blue: false,
            ceilings: TemperCeilings(),
            mockHTML: snapshot.html.isEmpty ? nil : snapshot.html,
            diagnosticsHook: configStore.config.diagnosticsHook
        )
        if let failure = outcome.failure {
            _ = sessions.snuff(id: outcome.sessionID)
            return failureResponse(failure, timeoutSeconds: 20)
        }
        guard let session = sessions.session(id: outcome.sessionID) else {
            return Wire.failure(.internalError, message: "the thawed session vanished")
        }
        session.recordNetworkTiming(network)
        await session.applyQuenchState(snapshot)
        ash.append([
            "event": .string("thaw"),
            "session": .string(session.id),
            "name": .string(name),
            "url": .string(snapshot.url),
        ])
        return Wire.success([
            "session": .string(session.id),
            "name": .string(name),
            "url": .string(snapshot.url),
            "title": .string(session.title),
            "controls": .int(snapshot.controls.count),
            "history": .int(snapshot.history.count),
            "nozzle": .string(resolved.name),
        ])
    }
}
