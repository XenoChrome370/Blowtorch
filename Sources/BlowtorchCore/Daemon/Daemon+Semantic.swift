import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Semantic location, intent-based action, and structured form understanding.
extension Daemon {
    // MARK: - Locate

    func locate(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "locate") {
        case .failure(let response):
            return response
        case .found(let session):
            let query = semanticQuery(request)
            guard !query.isEmpty else {
                return Wire.failure(
                    .badArguments,
                    message: "locate needs a role, name, text, or href",
                    hint: "bt locate \(session.id) --role button --name \"Sign in\""
                )
            }
            let document = await session.extractBeam()
            let url = (session.webView.url ?? session.currentURL)?.absoluteString ?? ""
            var resolution = SemanticLocator.resolve(query, in: document)
            var memoryState = memoryState(request: request, host: session.webView.url?.host)
            if resolution.resolved == nil, !resolution.ambiguous, memoryState == "requested",
               let remembered = memoryResolution(query: query, document: document, host: session.webView.url?.host) {
                resolution = remembered
                memoryState = "hit"
            } else if memoryState == "requested" {
                memoryState = "miss"
            }

            var fields = resolution.jsonFields
            fields["session"] = .string(session.id)
            fields["url"] = .string(url)
            fields["title"] = .string(session.title)
            fields["source"] = .string("network")
            fields["memory"] = .string(memoryState)
            if let resolved = resolution.resolved {
                fields["outline"] = .array([.string(resolved.outlineLine)])
            }
            return Wire.success(fields)
        }
    }

    // MARK: - Act

    func act(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "act") {
        case .failure(let response):
            return response
        case .found(let session):
            let query = semanticQuery(request)
            guard !query.isEmpty else {
                return Wire.failure(
                    .badArguments,
                    message: "act needs a role, name, text, or href",
                    hint: "bt act \(session.id) --role button --name \"Sign in\" --action click"
                )
            }
            let action = (request.options["action"]?.stringValue ?? "click").lowercased()
            guard ["click", "fill", "select", "press", "upload"].contains(action) else {
                return Wire.failure(
                    .badArguments,
                    message: "unknown act action '\(action)'",
                    hint: "click, fill, select, press, or upload"
                )
            }
            let value = request.options["value"]?.stringValue
            let key = request.options["key"]?.stringValue
            let files = request.options["files"]?.arrayValue?.compactMap(\.stringValue) ?? []
            switch action {
            case "fill", "select":
                guard value != nil else {
                    return Wire.failure(
                        .badArguments,
                        message: "act --action \(action) needs --value",
                        hint: "bt act \(session.id) --role textbox --name Email --action fill --value me@example.com"
                    )
                }
            case "press":
                guard let key, PageScript.canonicalKey(key) != nil else {
                    return Wire.failure(
                        .badArguments,
                        message: "act --action press needs a supported key",
                        hint: "Enter, Escape, Tab, Backspace, Space, Arrow*"
                    )
                }
            case "upload":
                guard !files.isEmpty else {
                    return Wire.failure(
                        .badArguments,
                        message: "act --action upload needs at least one --file",
                        hint: "bt act \(session.id) --role file --name Resume --action upload --file ./resume.pdf"
                    )
                }
                for file in files where !FileManager.default.fileExists(atPath: file) {
                    return Wire.failure(.badArguments, message: "no such file: \(file)", hint: "pass local paths")
                }
            default:
                break
            }

            let document = await session.extractBeam()
            let url = (session.webView.url ?? session.currentURL)?.absoluteString ?? ""
            var resolution = SemanticLocator.resolve(query, in: document)
            var memoryState = memoryState(request: request, host: session.webView.url?.host)
            if resolution.resolved == nil, !resolution.ambiguous, memoryState == "requested",
               let remembered = memoryResolution(query: query, document: document, host: session.webView.url?.host) {
                resolution = remembered
                memoryState = "hit"
            } else if memoryState == "requested" {
                memoryState = "miss"
            }

            if resolution.ambiguous, resolution.selectedBy != "nth" {
                var fields = resolution.jsonFields
                fields["session"] = .string(session.id)
                fields["url"] = .string(url)
                return Wire.failure(
                    .ambiguousTarget,
                    message: "\(resolution.totalCandidates) elements match; refine the locator or pass --nth",
                    hint: "bt locate \(session.id) --role \(query.role ?? "button") --name \"\(query.name ?? "")\"",
                    fields: fields
                )
            }
            guard let block = resolution.resolved else {
                var fields = resolution.jsonFields
                fields["session"] = .string(session.id)
                fields["url"] = .string(url)
                fields["memory"] = .string(memoryState)
                var hint = "bt outline \(session.id)"
                if resolution.nearMisses.isEmpty == false {
                    hint = "no exact match; rerun with --fuzzy to see near matches"
                } else if memoryState == "disabled" {
                    hint = "no match; enable local memory with `bt tune set memory_enabled true` and --memory"
                }
                return Wire.failure(
                    .notFound,
                    message: "no \(query.role ?? "element") named '\(query.name ?? query.text ?? "")'",
                    hint: hint,
                    fields: fields
                )
            }

            let target = ApprovalTarget(
                action: action,
                block: block.id,
                name: block.name.isEmpty ? block.text : block.name
            )
            let approval = approvalGate(request: request, session: session, target: target)
            if let failure = approval.failure { return failure }

            let result: TorchSession.PageActionResult
            switch action {
            case "click":
                result = await session.click(block.id)
            case "fill":
                result = await session.fill(block.id, text: value ?? "")
            case "select":
                result = await session.select(block.id, option: value ?? "")
            case "press":
                result = await session.press(PageScript.canonicalKey(key ?? "Enter") ?? "Enter", block: block.id)
            case "upload":
                result = await session.upload(block.id, files: files.map { URL(fileURLWithPath: $0) })
            default:
                return Wire.failure(.badArguments, message: "unknown act action '\(action)'")
            }

            ember.drop(url: (session.webView.url ?? session.currentURL)?.absoluteString ?? "")
            session.recordAction(block.id)
            var fields = actionResponse(sessionID: session.id, block: block.id, result: result)
            guard Wire.isOK(fields) else { return fields }
            fields["action"] = .string(action)
            fields["locator"] = .object(resolution.query.jsonObject)
            fields["matched"] = .object([
                "role": .string(block.role),
                "name": .string(block.name),
            ])
            fields["memory"] = .string(memoryState)
            if let id = approval.consumed?.id { fields["approval_id"] = .string(id) }

            if request.options["learn"]?.boolValue == true,
               configStore.config.memoryEnabled,
               let host = session.webView.url?.host
            {
                let added = memory.learn(host: host, blocks: document.blocks, forms: document.forms)
                fields["learned"] = .int(added)
            }

            var event: JSONObject = [
                "event": .string("action"),
                "verb": .string("act"),
                "action": .string(action),
                "session": .string(session.id),
                "block": .string(block.id),
                "target": .string(target.label),
                "locator": .object(resolution.query.jsonObject),
                "navigated": .bool(result.navigated),
            ]
            if let id = approval.consumed?.id { event["approval_id"] = .string(id) }
            switch action {
            case "fill", "select":
                if !result.sensitive { event["value"] = .string(value ?? "") }
            case "press":
                if let key { event["key"] = .string(key) }
            case "upload":
                event["files"] = .array(files.map(JSONValue.string))
            default:
                break
            }
            if result.sensitive || (action == "fill" && session.isSensitiveBlock(block.id)) {
                fields["sensitive"] = .bool(true)
                event["sensitive"] = .bool(true)
                event["text_redacted"] = .bool(true)
                event.removeValue(forKey: "value")
            }
            ash.append(event)
            return fields
        }
    }

    // MARK: - Forms

    func forms(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "forms") {
        case .failure(let response):
            return response
        case .found(let session):
            let document = await session.extractBeam()
            let url = (session.webView.url ?? session.currentURL)?.absoluteString ?? ""
            let report = FormSummarizer.summarize(document)
            var fields = report.jsonObject
            fields["session"] = .string(session.id)
            fields["url"] = .string(url)
            fields["title"] = .string(session.title)
            fields["source"] = .string("network")
            if let wanted = request.options["form"]?.stringValue, !wanted.isEmpty {
                let forms = report.forms.filter { $0.key == wanted || $0.id == wanted || $0.name == wanted }
                fields["forms"] = .array(forms.map { .object($0.jsonObject) })
                fields["form_count"] = .int(forms.count)
                fields["valid"] = .bool(forms.allSatisfy(\.valid))
                fields["submittable"] = .bool(forms.allSatisfy(\.submittable))
            }
            return Wire.success(fields)
        }
    }

    // MARK: - Query helpers

    func semanticQuery(_ request: WireRequest) -> SemanticQuery {
        SemanticQuery(
            role: request.options["role"]?.stringValue,
            name: request.options["name"]?.stringValue,
            text: request.options["text"]?.stringValue,
            href: request.options["href"]?.stringValue,
            fuzzy: request.options["fuzzy"]?.boolValue ?? false,
            max: request.options["max"]?.intValue ?? 20,
            nth: request.options["nth"]?.intValue
        )
    }

    func memoryState(request: WireRequest, host: String?) -> String {
        guard request.options["memory"]?.boolValue == true, host != nil else { return "off" }
        if !configStore.config.memoryEnabled { return "disabled" }
        return "requested"
    }

    func memoryResolution(
        query: SemanticQuery,
        document: BeamDocument,
        host: String?
    ) -> SemanticResolution? {
        guard configStore.config.memoryEnabled, let host, !host.isEmpty else { return nil }
        let suggestions = memory.suggest(
            host: host,
            role: query.role,
            name: query.name,
            fuzzy: query.fuzzy
        )
        for suggestion in suggestions {
            // Re-resolve the remembered name against the live page. A stale
            // memory can suggest a name, but it can never click on its own.
            let liveQuery = SemanticQuery(
                role: suggestion.role,
                name: suggestion.name,
                fuzzy: false,
                max: 5
            )
            let live = SemanticLocator.resolve(liveQuery, in: document)
            if live.resolved != nil, !live.ambiguous {
                var resolution = live
                resolution.query = query
                resolution.source = "memory"
                resolution.memoryKey = suggestion.key
                return resolution
            }
        }
        return nil
    }
}

/// The identity an approval is bound to. Both human-readable text and a digest
/// travel in the record; consumption compares the digest.
struct ApprovalTarget: Equatable, Sendable {
    var action: String
    var block: String?
    var name: String?

    var label: String {
        var parts = [action]
        if let block { parts.append("block \(block)") }
        if let name, !name.isEmpty { parts.append("\"\(name)\"") }
        return parts.joined(separator: " ")
    }

    /// The digest input. Using the resolved block id plus accessible name makes
    /// a navigation or a changed target invalidate the approval.
    var signature: String {
        [action, block ?? "", name ?? ""].joined(separator: "\u{1f}")
    }
}
