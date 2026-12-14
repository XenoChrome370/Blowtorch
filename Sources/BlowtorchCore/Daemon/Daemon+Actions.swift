import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Click, fill, select, press, upload, wait-for, navigation, look.
extension Daemon {
    // MARK: - Actions

    func runAction(
        _ request: WireRequest,
        verb: String,
        action: (TorchSession, String) async -> TorchSession.PageActionResult
    ) async -> JSONObject {
        switch requireSession(request, verb: verb) {
        case .failure(let response):
            return response
        case .found(let session):
            guard request.arguments.count >= 2 else {
                return Wire.failure(.badArguments, message: "\(verb) needs a block id", hint: "bt outline \(session.id)")
            }
            let block = request.arguments[1]
            guard PageScript.isBlockID(block) else {
                return Wire.failure(.badArguments, message: "not a block id: \(block)", hint: "bt outline \(session.id)")
            }
            let gate = approvalGate(
                request: request,
                session: session,
                target: ApprovalTarget(action: verb, block: block, name: nil)
            )
            if let failure = gate.failure { return failure }
            let result = await action(session, block)
            ember.drop(url: (session.webView.url ?? session.currentURL)?.absoluteString ?? "")
            session.recordAction(block)
            var response = actionResponse(sessionID: session.id, block: block, result: result)
            if let id = gate.consumed?.id { response["approval_id"] = .string(id) }
            var event: JSONObject = [
                "event": .string("action"),
                "verb": .string(verb),
                "session": .string(session.id),
                "block": .string(block),
                "navigated": .bool(result.navigated),
            ]
            if let id = gate.consumed?.id { event["approval_id"] = .string(id) }
            ash.append(event)
            return response
        }
    }

    func click(_ request: WireRequest) async -> JSONObject {
        await runAction(request, verb: "click") { session, block in
            await session.click(block)
        }
    }

    func fill(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "fill") {
        case .failure(let response):
            return response
        case .found(let session):
            guard request.arguments.count >= 3 else {
                return Wire.failure(.badArguments, message: "fill needs a block id and text", hint: "bt fill \(session.id) b3 hello")
            }
            let block = request.arguments[1]
            guard PageScript.isBlockID(block) else {
                return Wire.failure(.badArguments, message: "not a block id: \(block)", hint: "bt outline \(session.id)")
            }
            let text = request.arguments[2...].joined(separator: " ")
            let gate = approvalGate(
                request: request,
                session: session,
                target: ApprovalTarget(action: "fill", block: block, name: nil)
            )
            if let failure = gate.failure { return failure }
            let result = await session.fill(block, text: text)
            ember.drop(url: (session.webView.url ?? session.currentURL)?.absoluteString ?? "")
            session.recordAction(block)
            var response = actionResponse(sessionID: session.id, block: block, result: result)
            if let id = gate.consumed?.id { response["approval_id"] = .string(id) }
            let sensitive = result.sensitive || session.isSensitiveBlock(block)
            if sensitive { response["sensitive"] = .bool(true) }
            var event: JSONObject = [
                "event": .string("action"),
                "verb": .string("fill"),
                "session": .string(session.id),
                "block": .string(block),
                "navigated": .bool(result.navigated),
            ]
            if sensitive {
                event["sensitive"] = .bool(true)
                event["text_redacted"] = .bool(true)
            } else {
                event["text"] = .string(text)
            }
            if let id = gate.consumed?.id { event["approval_id"] = .string(id) }
            ash.append(event)
            return response
        }
    }

    func select(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "select") {
        case .failure(let response):
            return response
        case .found(let session):
            guard request.arguments.count >= 3 else {
                return Wire.failure(.badArguments, message: "select needs a block id and option", hint: "bt select \(session.id) b4 Blue")
            }
            let block = request.arguments[1]
            guard PageScript.isBlockID(block) else {
                return Wire.failure(.badArguments, message: "not a block id: \(block)", hint: "bt outline \(session.id)")
            }
            let gate = approvalGate(
                request: request,
                session: session,
                target: ApprovalTarget(action: "select", block: block, name: nil)
            )
            if let failure = gate.failure { return failure }
            let result = await session.select(block, option: request.arguments[2])
            ember.drop(url: (session.webView.url ?? session.currentURL)?.absoluteString ?? "")
            session.recordAction(block)
            var response = actionResponse(sessionID: session.id, block: block, result: result)
            if let id = gate.consumed?.id { response["approval_id"] = .string(id) }
            var event: JSONObject = [
                "event": .string("action"),
                "verb": .string("select"),
                "session": .string(session.id),
                "block": .string(block),
                "option": .string(request.arguments[2]),
                "navigated": .bool(result.navigated),
            ]
            if let id = gate.consumed?.id { event["approval_id"] = .string(id) }
            ash.append(event)
            return response
        }
    }

    func press(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "press") {
        case .failure(let response):
            return response
        case .found(let session):
            guard request.arguments.count >= 2 else {
                return Wire.failure(.badArguments, message: "press needs a key", hint: "bt press \(session.id) Enter")
            }
            guard let key = PageScript.canonicalKey(request.arguments[1]) else {
                return Wire.failure(.badArguments, message: "unknown key '\(request.arguments[1])'", hint: "Enter, Escape, Tab, Backspace, Space, Arrow*")
            }
            let block = request.options["on"]?.stringValue
            if let block, !PageScript.isBlockID(block) {
                return Wire.failure(.badArguments, message: "not a block id: \(block)", hint: "bt outline \(session.id)")
            }
            let gate = approvalGate(
                request: request,
                session: session,
                target: ApprovalTarget(action: "press", block: block, name: nil)
            )
            if let failure = gate.failure { return failure }
            let result = await session.press(key, block: block)
            ember.drop(url: (session.webView.url ?? session.currentURL)?.absoluteString ?? "")
            session.recordAction(block)
            var response = actionResponse(sessionID: session.id, block: block, result: result)
            if let id = gate.consumed?.id { response["approval_id"] = .string(id) }
            var fields: JSONObject = [
                "event": .string("action"),
                "verb": .string("press"),
                "session": .string(session.id),
                "key": .string(key),
                "navigated": .bool(result.navigated),
            ]
            if let block { fields["block"] = .string(block) }
            if let id = gate.consumed?.id { fields["approval_id"] = .string(id) }
            ash.append(fields)
            return response
        }
    }

    func upload(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "upload") {
        case .failure(let response):
            return response
        case .found(let session):
            guard request.arguments.count >= 3 else {
                return Wire.failure(.badArguments, message: "upload needs a block id and file paths", hint: "bt upload \(session.id) b7 ./resume.pdf")
            }
            let block = request.arguments[1]
            guard PageScript.isBlockID(block) else {
                return Wire.failure(.badArguments, message: "not a block id: \(block)", hint: "bt outline \(session.id)")
            }
            let files = request.arguments[2...].map { URL(fileURLWithPath: $0) }
            for file in files where !FileManager.default.fileExists(atPath: file.path) {
                return Wire.failure(.badArguments, message: "no such file: \(file.path)", hint: "pass local paths")
            }
            let gate = approvalGate(
                request: request,
                session: session,
                target: ApprovalTarget(action: "upload", block: block, name: nil)
            )
            if let failure = gate.failure { return failure }
            let result = await session.upload(block, files: files)
            ember.drop(url: (session.webView.url ?? session.currentURL)?.absoluteString ?? "")
            session.recordAction(block)
            var response = actionResponse(sessionID: session.id, block: block, result: result)
            if let id = gate.consumed?.id { response["approval_id"] = .string(id) }
            var event: JSONObject = [
                "event": .string("action"),
                "verb": .string("upload"),
                "session": .string(session.id),
                "block": .string(block),
                "files": .array(files.map { .string($0.path) }),
                "navigated": .bool(result.navigated),
            ]
            if let id = gate.consumed?.id { event["approval_id"] = .string(id) }
            ash.append(event)
            return response
        }
    }

    func waitFor(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "wait-for") {
        case .failure(let response):
            return response
        case .found(let session):
            let text = request.arguments.dropFirst().joined(separator: " ")
            guard !text.isEmpty else {
                return Wire.failure(.badArguments, message: "wait-for needs text", hint: "bt wait-for \(session.id) Results")
            }
            let timeout = max(0.1, (request.options["timeout_ms"]?.doubleValue ?? 10_000) / 1000)
            let poll = max(0.05, (request.options["poll_ms"]?.doubleValue ?? 200) / 1000)
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                let document = await session.extractBeam()
                if let block = document.blocks.first(where: { matches($0, text) }) {
                    ember.store(
                        document,
                        url: (session.webView.url ?? session.currentURL)?.absoluteString ?? "",
                        title: session.title,
                        nozzle: session.nozzleName
                    )
                    return Wire.success([
                        "session": .string(session.id),
                        "block": .string(block.id),
                        "text": .string(block.text.isEmpty ? block.name : block.text),
                        "url": .string((session.webView.url ?? session.currentURL)?.absoluteString ?? ""),
                        "title": .string(session.title),
                    ])
                }
                try? await Task.sleep(nanoseconds: UInt64(poll * 1_000_000_000))
            }
            return Wire.failure(
                .timeout,
                message: "'\(text)' did not appear within \(Int(timeout))s",
                hint: "raise --timeout or check bt logs"
            )
        }
    }

    func matches(_ block: BeamBlock, _ text: String) -> Bool {
        let haystack = [block.text, block.name, block.value ?? ""].joined(separator: "\n")
        return haystack.range(of: text, options: [.caseInsensitive]) != nil
    }

    // MARK: - Navigation

    func navigate(_ request: WireRequest, verb: String) async -> JSONObject {
        switch requireSession(request, verb: verb) {
        case .failure(let response):
            return response
        case .found(let session):
            let timeout = max(1, (request.options["timeout_ms"]?.doubleValue ?? 30_000) / 1000)
            let direction: TorchSession.NavigationDirection
            var target: URL?
            switch verb {
            case "back":
                direction = .back
            case "forward":
                direction = .forward
            case "reload":
                direction = .reload
            case "goto":
                guard request.arguments.count >= 2, let url = Self.normalizeURL(request.arguments[1]) else {
                    return Wire.failure(.badArguments, message: "goto needs an http(s) URL", hint: "bt goto \(session.id) https://example.com")
                }
                target = url
                direction = .goto(url)
            default:
                return Wire.failure(.badArguments, message: "unknown navigation verb \(verb)")
            }

            if let target {
                if let failure = await refractoryFailure(
                    url: target,
                    userAgent: session.userAgent,
                    allow: downloadAllow(request),
                    ignoreRobots: session.ignoreRobots
                ) {
                    return failure
                }
                if let mock = mockHTML(for: target, request: request, session: session) {
                    await session.loadHTML(mock, baseURL: target, timeout: timeout)
                    ember.drop(url: target.absoluteString)
                    ash.append([
                        "event": .string("navigate"),
                        "verb": .string("goto"),
                        "session": .string(session.id),
                        "url": .string(target.absoluteString),
                        "mocked": .bool(true),
                    ])
                    return Wire.success([
                        "session": .string(session.id),
                        "url": .string(target.absoluteString),
                        "title": .string(session.title),
                        "status": .null,
                        "timing": .object((session.lastTiming ?? NavigationTiming()).jsonObject()),
                        "flame": .object(session.flameTiming.jsonObject()),
                        "source": .string("mock"),
                        "mocked": .bool(true),
                    ])
                }
            }

            let probeURL = target ?? session.webView.url ?? session.currentURL
            let probe = probeURL.map { url in Task { await TimingProbe.measure(url) } }
            guard let outcome = await session.navigate(direction, timeout: timeout) else {
                _ = await probe?.value
                return Wire.failure(.notFound, message: "session \(session.id) has no \(verb) history", hint: "bt ps")
            }
            session.recordNetworkTiming(await probe?.value)
            if let failure = outcome.failure {
                return failureResponse(failure, timeoutSeconds: timeout)
            }
            ember.drop(url: outcome.url)
            ash.append([
                "event": .string("navigate"),
                "verb": .string(verb),
                "session": .string(session.id),
                "url": .string(outcome.url),
                "status": outcome.status.map(JSONValue.int) ?? .null,
                "bytes": .int(responseBytes(session.lastResponseHeaders)),
                "text_ms": .int(outcome.timing.textMs),
            ])
            return Wire.success([
                "session": .string(session.id),
                "url": .string(outcome.url),
                "title": .string(outcome.title),
                "status": outcome.status.map(JSONValue.int) ?? .null,
                "timing": .object((session.lastTiming ?? outcome.timing).jsonObject()),
                "flame": .object(session.flameTiming.jsonObject()),
                "source": .string("network"),
            ])
        }
    }

    // MARK: - Look

    func look(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "look") {
        case .failure(let response):
            return response
        case .found(let session):
            let full = request.options["full"]?.boolValue ?? false
            guard let shot = await session.snapshot(fullWidth: full) else {
                return Wire.failure(.pageFailure, message: "could not capture the page")
            }
            let stamp = Int(Date().timeIntervalSince1970 * 1000)
            let file = paths.looksDirectory.appendingPathComponent("\(session.id)-\(stamp).png")
            do {
                try shot.data.write(to: file, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            } catch {
                return Wire.failure(.internalError, message: "could not write \(file.path): \(error.localizedDescription)")
            }
            return Wire.success([
                "session": .string(session.id),
                "path": .string(file.path),
                "bytes": .int(shot.data.count),
                "width": .int(shot.width),
                "height": .int(shot.height),
                "url": .string((session.webView.url ?? session.currentURL)?.absoluteString ?? ""),
                "title": .string(session.title),
            ])
        }
    }
}
