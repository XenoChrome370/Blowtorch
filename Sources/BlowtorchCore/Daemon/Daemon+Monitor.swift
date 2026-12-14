import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Bounded, condition-based monitoring. Each request polls the live DOM locally
/// (no network reload) until its condition or timeout, then returns. There is no
/// background polling service.
extension Daemon {
    func monitor(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "monitor") {
        case .failure(let response):
            return response
        case .found(let session):
            guard let condition = monitorCondition(request) else {
                return Wire.failure(
                    .badArguments,
                    message: "monitor needs a condition",
                    hint: "bt monitor \(session.id) --until-text \"Order confirmed\""
                )
            }
            if case .changed(let block) = condition, !PageScript.isBlockID(block) {
                return Wire.failure(.badArguments, message: "not a block id: \(block)", hint: "bt outline \(session.id)")
            }

            let timeout = min(300, max(0.1, (request.options["timeout_ms"]?.doubleValue ?? 30_000) / 1000))
            let poll = min(10, max(0.1, (request.options["poll_ms"]?.doubleValue ?? 500) / 1000))
            let maxPolls = min(10_000, max(1, request.options["max_polls"]?.intValue ?? 10_000))
            let started = Date()

            let baselineDocument = await session.extractBeam()
            let baselineURL = (session.webView.url ?? session.currentURL)?.absoluteString ?? ""
            let baseline = MonitorBaseline(
                blocks: baselineDocument.blocks,
                contentHash: baselineDocument.contentHash,
                semanticHash: baselineDocument.semanticHash,
                url: baselineURL,
                title: session.title
            )

            var polls = 0
            var current = baselineDocument
            var currentURL = baselineURL
            var currentTitle = session.title

            while true {
                if Task.isCancelled {
                    return Wire.failure(
                        .interrupted,
                        message: "monitor was interrupted",
                        fields: monitorSummary(
                            condition: condition,
                            session: session,
                            url: currentURL,
                            title: currentTitle,
                            elapsed: Date().timeIntervalSince(started),
                            polls: polls,
                            contentHash: current.contentHash
                        )
                    )
                }
                if let match = MonitorConditionEvaluator.evaluate(
                    condition,
                    current: current,
                    url: currentURL,
                    title: currentTitle,
                    baseline: baseline
                ) {
                    return monitorSuccess(
                        session: session,
                        condition: condition,
                        match: match,
                        baseline: baseline,
                        current: current,
                        url: currentURL,
                        title: currentTitle,
                        elapsed: Date().timeIntervalSince(started),
                        polls: polls
                    )
                }
                let elapsed = Date().timeIntervalSince(started)
                if elapsed >= timeout || polls >= maxPolls {
                    var fields = monitorSummary(
                        condition: condition,
                        session: session,
                        url: currentURL,
                        title: currentTitle,
                        elapsed: elapsed,
                        polls: polls,
                        contentHash: current.contentHash
                    )
                    fields["changed"] = .bool(false)
                    fields["met"] = .bool(false)
                    fields["reason"] = .string("timeout")
                    ash.append([
                        "event": .string("monitor"),
                        "session": .string(session.id),
                        "met": .bool(false),
                        "condition": .object(condition.jsonObject),
                        "polls": .int(polls),
                        "elapsed_ms": .int(Int(elapsed * 1000)),
                    ])
                    return Wire.failure(
                        .timeout,
                        message: "monitor timed out after \(String(format: "%.1f", elapsed))s waiting for \(condition.description)",
                        hint: "raise --timeout, or inspect the page with bt read",
                        fields: fields
                    )
                }
                try? await Task.sleep(nanoseconds: UInt64(poll * 1_000_000_000))
                polls += 1
                current = await session.extractBeam()
                currentURL = (session.webView.url ?? session.currentURL)?.absoluteString ?? currentURL
                currentTitle = session.title
            }
        }
    }

    private func monitorCondition(_ request: WireRequest) -> MonitorCondition? {
        if let text = request.options["until_text"]?.stringValue, !text.isEmpty {
            return .text(text)
        }
        if let text = request.options["until_gone"]?.stringValue, !text.isEmpty {
            return .gone(text)
        }
        if let block = request.options["until_changed"]?.stringValue, !block.isEmpty {
            return .changed(block: block)
        }
        if let raw = request.options["until_url"]?.stringValue, !raw.isEmpty {
            return .url(Self.normalizeURL(raw)?.absoluteString ?? raw)
        }
        if let title = request.options["until_title"]?.stringValue, !title.isEmpty {
            return .title(title)
        }
        if request.options["until_any_change"]?.boolValue == true {
            return .anyChange
        }
        return nil
    }

    private func monitorSuccess(
        session: TorchSession,
        condition: MonitorCondition,
        match: MonitorMatch,
        baseline: MonitorBaseline,
        current: BeamDocument,
        url: String,
        title: String,
        elapsed: TimeInterval,
        polls: Int
    ) -> JSONObject {
        var fields = monitorSummary(
            condition: condition,
            session: session,
            url: url,
            title: title,
            elapsed: elapsed,
            polls: polls,
            contentHash: current.contentHash
        )
        fields["changed"] = .bool(true)
        fields["met"] = .bool(true)
        for (key, value) in match.jsonObject { fields[key] = value }
        // Return only the differences that actually exist, not a copy of the page.
        let diff = Flicker.diff(old: baseline.blocks, new: current.blocks)
        for (key, value) in diff.jsonFields { fields[key] = value }
        // Flicker's `changed` is a count; the monitor's is the boolean contract
        // field. Keep both without ambiguity.
        fields["modified_blocks"] = .int(diff.changed)
        fields["changed"] = .bool(true)
        ash.append([
            "event": .string("monitor"),
            "session": .string(session.id),
            "met": .bool(true),
            "condition": .object(condition.jsonObject),
            "reason": .string(match.reason),
            "polls": .int(polls),
            "elapsed_ms": .int(Int(elapsed * 1000)),
            "changed": .int(diff.changed),
            "added": .int(diff.added),
            "removed": .int(diff.removed),
        ])
        return Wire.success(fields)
    }

    private func monitorSummary(
        condition: MonitorCondition,
        session: TorchSession,
        url: String,
        title: String,
        elapsed: TimeInterval,
        polls: Int,
        contentHash: String
    ) -> JSONObject {
        [
            "session": .string(session.id),
            "url": .string(url),
            "title": .string(title),
            "condition": .object(condition.jsonObject),
            "elapsed_ms": .int(Int(elapsed * 1000)),
            "polls": .int(polls),
            "content_hash": .string(contentHash),
        ]
    }
}
