import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Flicker — change detection between two beams.
extension Daemon {
    // MARK: - Flicker

    func flicker(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "flicker") {
        case .failure(let response):
            return response
        case .found(let session):
            guard let url = session.webView.url ?? session.currentURL else {
                return Wire.failure(.pageFailure, message: "the session has no current URL")
            }
            let timeout = max(1, (request.options["timeout_ms"]?.doubleValue ?? 30_000) / 1000)
            let since = request.options["since"]?.stringValue
            let entry = ember.entry(forURL: url.absoluteString)

            var baseBlocks: [BeamBlock] = []
            var baseHash: String?
            var haveBase = false
            if let since {
                if let entry, entry.contentHash.hasPrefix(since) {
                    baseBlocks = entry.blocks
                    baseHash = entry.contentHash
                    haveBase = true
                } else {
                    baseHash = since
                }
            } else if let entry {
                baseBlocks = entry.blocks
                baseHash = entry.contentHash
                haveBase = true
            }

            // A mocked or locally restored document has no network response to
            // revalidate; compare against the live DOM instead of probing.
            let localOnly = session.lastDocumentSource != "network"
            let check: ChangeCheck = localOnly
                ? .unknown
                : await ConditionalProbe.check(url: url, validators: session.validators)
            if case .unchanged(let kind) = check, haveBase {
                ash.append([
                    "event": .string("flicker"),
                    "session": .string(session.id),
                    "changed": .bool(false),
                    "checked": .string(kind),
                ])
                var fields = ChangeSet(
                    changes: [],
                    added: 0,
                    removed: 0,
                    changed: 0,
                    unchanged: baseBlocks.count
                ).jsonFields
                fields["session"] = .string(session.id)
                fields["url"] = .string(url.absoluteString)
                fields["changed"] = .bool(false)
                fields["since"] = baseHash.map(JSONValue.string) ?? .null
                fields["content_hash"] = .string(baseHash ?? "")
                fields["checked"] = .string(kind)
                fields["extracted"] = .bool(false)
                return Wire.success(fields)
            }

            let document: BeamDocument
            let finalURL: String
            if localOnly || check == .unreachable {
                // Probe failed or the page never came from the network: the
                // already-loaded DOM is the local truth. No page failure here.
                document = await session.extractBeam()
                finalURL = (session.webView.url ?? url).absoluteString
            } else {
                let probe = Task { await TimingProbe.measure(url) }
                let outcome = await session.navigate(.reload, timeout: timeout)
                session.recordNetworkTiming(await probe.value)
                if let outcome, let failure = outcome.failure {
                    return failureResponse(failure, timeoutSeconds: timeout)
                }
                document = await session.extractBeam()
                finalURL = (session.webView.url ?? url).absoluteString
            }
            ember.store(document, url: finalURL, title: session.title, nozzle: session.nozzleName)
            let changes = Flicker.diff(old: baseBlocks, new: document.blocks)
            var fields = changes.jsonFields
            fields["session"] = .string(session.id)
            fields["url"] = .string(finalURL)
            fields["changed"] = .bool(!changes.isEmpty)
            fields["since"] = baseHash.map(JSONValue.string) ?? .null
            fields["content_hash"] = .string(document.contentHash)
            fields["checked"] = .string(check.state)
            fields["extracted"] = .bool(true)
            if !haveBase {
                fields["note"] = .string("no base snapshot for this hash; the whole beam is returned as additions")
            }
            ash.append([
                "event": .string("flicker"),
                "session": .string(session.id),
                "changed": .bool(!changes.isEmpty),
                "added": .int(changes.added),
                "removed": .int(changes.removed),
                "modified": .int(changes.changed),
            ])
            return Wire.success(fields)
        }
    }
}
