import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Unified diagnostics from public WebKit/DOM interfaces. This is deliberately
/// not a DevTools network inspector: WebKit does not expose request or response
/// bodies, and Performance Resource Timing is the only resource inventory.
extension Daemon {
    func diagnose(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "diagnose") {
        case .failure(let response):
            return response
        case .found(let session):
            let url = (session.webView.url ?? session.currentURL)?.absoluteString ?? ""
            guard let page = await session.diagnostics() else {
                return Wire.failure(
                    .pageFailure,
                    message: "the page could not be inspected",
                    hint: "the document may still be loading; retry after bt wait-for",
                    fields: [
                        "session": .string(session.id),
                        "url": .string(url),
                        "title": .string(session.title),
                        "loading": .bool(session.isLoading),
                    ]
                )
            }

            let resources = page["resources"]?.arrayValue ?? []
            let failed = resources.filter { ($0["status"]?.intValue ?? 0) >= 400 }
            let slowest = resources
                .sorted { ($0["duration_ms"]?.intValue ?? 0) > ($1["duration_ms"]?.intValue ?? 0) }
                .prefix(5)
            let totalBytes = resources.reduce(0) { $0 + ($1["transfer_bytes"]?.intValue ?? 0) }
            let console = page["console"]?.objectValue ?? [:]

            var navigation: JSONObject = [
                "status": .string(navigationStatus(session)),
                "source": .string(session.lastDocumentSource),
                "can_go_back": .bool(session.canGoBack),
                "can_go_forward": .bool(session.canGoForward),
                "timing": .object((session.lastTiming ?? NavigationTiming()).jsonObject()),
                "flame": .object(session.flameTiming.jsonObject()),
            ]
            if let failure = session.lastFailure {
                navigation["failure"] = .string(String(describing: failure))
            }
            if let block = session.lastActionBlock {
                navigation["last_action_block"] = .string(block)
            }

            var dom: JSONObject = [:]
            for key in ["ready_state", "content_type", "charset", "visibility", "body_text_length", "stamped_blocks", "instrumented"] {
                if let value = page[key] { dom[key] = value }
            }

            var fields: JSONObject = [
                "session": .string(session.id),
                "url": .string(url),
                "title": .string(session.title.isEmpty ? (page["title"]?.stringValue ?? "") : session.title),
                "http_status": session.status.map(JSONValue.int) ?? .null,
                "loading": .bool(session.isLoading),
                "source": .string(session.lastDocumentSource),
                "navigation": .object(navigation),
                "dom": .object(dom),
                "console": .object([
                    "captured": .bool(page["instrumented"]?.boolValue ?? false),
                    "errors": console["errors"] ?? .array([]),
                    "warnings": console["warnings"] ?? .array([]),
                ]),
                "resources": .object([
                    "count": .int(resources.count),
                    "transfer_bytes": .int(totalBytes),
                    "failed": .array(failed.map { $0 }),
                    "slowest": .array(slowest.map { $0 }),
                ]),
                "navigation_timing": page["navigation"] ?? .null,
                "extraction": .object([
                    "has_beam": .bool(session.lastBeamHash != nil),
                    "content_hash": session.lastBeamHash.map(JSONValue.string) ?? .null,
                    "sensitive_blocks": .int(session.sensitiveBlocks.count),
                    "stamped_blocks": page["stamped_blocks"] ?? .int(0),
                ]),
                "limitations": .array([
                    .string("WebKit does not expose request or response bodies"),
                    .string("resource timing reports Transfer Timing data, not a complete failure list"),
                    .string("console capture starts when the diagnostics hook is installed"),
                ]),
            ]
            if !configStore.config.diagnosticsHook {
                fields["instrumentation"] = .string("disabled by diagnostics_hook")
            }
            return Wire.success(fields)
        }
    }

    private func navigationStatus(_ session: TorchSession) -> String {
        if session.isLoading { return "loading" }
        if session.lastFailure != nil { return "failed" }
        return "settled"
    }
}
