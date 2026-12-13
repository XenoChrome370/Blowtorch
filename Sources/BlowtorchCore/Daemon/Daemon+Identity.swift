import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Cookies, storage, headers — inspecting and repairing an identity.
extension Daemon {
    // MARK: - Cookies, storage, headers

    func cookies(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "cookies") {
        case .failure(let response):
            return response
        case .found(let session):
            let action = request.arguments.count >= 2 ? request.arguments[1] : "list"
            let name = request.arguments.count >= 3 ? request.arguments[2] : nil
            let all = await session.allCookies()

            switch action {
            case "list":
                let listed = all.sorted {
                    ($0.domain, $0.name) < ($1.domain, $1.name)
                }
                return Wire.success([
                    "session": .string(session.id),
                    "nozzle": .string(session.nozzleName),
                    "cookies": .array(listed.map { .object(CookieJar.json($0)) }),
                    "count": .int(listed.count),
                ])
            case "get":
                guard let name else {
                    return Wire.failure(.badArguments, message: "cookies get needs a name", hint: "bt cookies \(session.id) list")
                }
                let matches = all.filter { $0.name == name }
                guard let first = matches.first else {
                    return Wire.failure(.notFound, message: "no cookie '\(name)'", hint: "bt cookies \(session.id) list")
                }
                return Wire.success([
                    "session": .string(session.id),
                    "nozzle": .string(session.nozzleName),
                    "cookie": .object(CookieJar.json(first)),
                    "count": .int(matches.count),
                ])
            case "set":
                guard let name, request.arguments.count >= 4 else {
                    return Wire.failure(
                        .badArguments,
                        message: "cookies set needs a name and value",
                        hint: "bt cookies \(session.id) set session abc123 --domain example.com"
                    )
                }
                let value = request.arguments[3]
                guard let host = request.options["domain"]?.stringValue
                    ?? (session.webView.url ?? session.currentURL)?.host
                else {
                    return Wire.failure(.badArguments, message: "no domain for the cookie")
                }
                var properties: [HTTPCookiePropertyKey: Any] = [
                    .name: name,
                    .value: value,
                    .domain: host,
                    .path: request.options["path"]?.stringValue ?? "/",
                ]
                if request.options["secure"]?.boolValue == true
                    || (session.webView.url ?? session.currentURL)?.scheme == "https"
                {
                    properties[.secure] = "TRUE"
                }
                if let expires = request.options["expires"]?.doubleValue {
                    properties[.expires] = Date(timeIntervalSince1970: expires)
                }
                guard let cookie = HTTPCookie(properties: properties) else {
                    return Wire.failure(.badArguments, message: "could not build a cookie for '\(name)'")
                }
                await session.setCookie(cookie)
                log.info("cookie set \(name) for \(session.nozzleName)")
                return Wire.success([
                    "session": .string(session.id),
                    "nozzle": .string(session.nozzleName),
                    "applied": .bool(true),
                    "cookie": .object(CookieJar.json(cookie)),
                ])
            case "delete":
                guard let name else {
                    return Wire.failure(.badArguments, message: "cookies delete needs a name", hint: "bt cookies \(session.id) list")
                }
                let matches = all.filter { $0.name == name }
                guard !matches.isEmpty else {
                    return Wire.failure(.notFound, message: "no cookie '\(name)'")
                }
                for cookie in matches { await session.deleteCookie(cookie) }
                log.info("cookie delete \(name) for \(session.nozzleName)")
                return Wire.success([
                    "session": .string(session.id),
                    "nozzle": .string(session.nozzleName),
                    "applied": .bool(true),
                    "deleted": .int(matches.count),
                ])
            default:
                return Wire.failure(.badArguments, message: "unknown cookies action '\(action)'", hint: "bt cookies <id> list|get|set|delete")
            }
        }
    }

    func storageCommand(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "storage") {
        case .failure(let response):
            return response
        case .found(let session):
            let action = request.arguments.count >= 2 ? request.arguments[1] : "list"
            let area = request.options["area"]?.stringValue ?? "local"
            guard area == "local" || area == "session" else {
                return Wire.failure(.badArguments, message: "--area must be local or session")
            }

            switch action {
            case "list":
                let local = await session.storageList("local")
                let sessionStorage = await session.storageList("session")
                return Wire.success([
                    "session": .string(session.id),
                    "nozzle": .string(session.nozzleName),
                    "local": .object(local.mapValues(JSONValue.string)),
                    "session_storage": .object(sessionStorage.mapValues(JSONValue.string)),
                    "count": .int(local.count + sessionStorage.count),
                ])
            case "get":
                guard request.arguments.count >= 3 else {
                    return Wire.failure(.badArguments, message: "storage get needs a key", hint: "bt storage \(session.id) list")
                }
                let key = request.arguments[2]
                let result = await session.storageGet(area, key: key)
                guard result.found else {
                    return Wire.failure(.notFound, message: "no \(area) storage key '\(key)'")
                }
                return Wire.success([
                    "session": .string(session.id),
                    "nozzle": .string(session.nozzleName),
                    "area": .string(area),
                    "key": .string(key),
                    "value": result.value.map(JSONValue.string) ?? .null,
                ])
            case "set":
                guard request.arguments.count >= 4 else {
                    return Wire.failure(.badArguments, message: "storage set needs a key and value", hint: "bt storage \(session.id) set token abc --area local")
                }
                let key = request.arguments[2]
                let value = request.arguments[3]
                guard await session.storageSet(area, key: key, value: value) else {
                    return Wire.failure(.scriptError, message: "the page rejected the storage write")
                }
                return Wire.success([
                    "session": .string(session.id),
                    "nozzle": .string(session.nozzleName),
                    "area": .string(area),
                    "key": .string(key),
                    "applied": .bool(true),
                ])
            case "delete":
                guard request.arguments.count >= 3 else {
                    return Wire.failure(.badArguments, message: "storage delete needs a key")
                }
                let key = request.arguments[2]
                let result = await session.storageDelete(area, key: key)
                switch result {
                case "ok":
                    return Wire.success([
                        "session": .string(session.id),
                        "nozzle": .string(session.nozzleName),
                        "area": .string(area),
                        "key": .string(key),
                        "applied": .bool(true),
                    ])
                case "missing":
                    return Wire.failure(.notFound, message: "no \(area) storage key '\(key)'")
                default:
                    return Wire.failure(.scriptError, message: "the page rejected the storage delete")
                }
            default:
                return Wire.failure(.badArguments, message: "unknown storage action '\(action)'", hint: "bt storage <id> list|get|set|delete")
            }
        }
    }

    func headersCommand(_ request: WireRequest) -> JSONObject {
        switch requireSession(request, verb: "headers") {
        case .failure(let response):
            return response
        case .found(let session):
            let reveal = request.options["reveal"]?.boolValue ?? false
            let revealRequested = request.options["reveal_requested"]?.boolValue ?? false

            var requestHeaders = session.lastRequestHeaders
            if requestHeaders["User-Agent"] == nil, let userAgent = session.userAgent {
                requestHeaders["User-Agent"] = userAgent
            }
            let requestRedacted = redactHeaders(requestHeaders, reveal: reveal)
            let responseRedacted = redactHeaders(session.lastResponseHeaders, reveal: reveal)

            var fields: JSONObject = [
                "session": .string(session.id),
                "nozzle": .string(session.nozzleName),
                "url": .string((session.webView.url ?? session.currentURL)?.absoluteString ?? ""),
                "status": session.status.map(JSONValue.int) ?? .null,
                "revealed": .bool(reveal),
                "request": .object(requestRedacted.map.mapValues(JSONValue.string)),
                "response": .object(responseRedacted.map.mapValues(JSONValue.string)),
                "redacted": .array((requestRedacted.redacted + responseRedacted.redacted).map(JSONValue.string)),
            ]
            if revealRequested, !reveal {
                fields["reveal_refused"] = .bool(true)
                fields["hint"] = .string("pass --yes or run on a TTY to reveal sensitive headers")
            }
            return Wire.success(fields)
        }
    }

    func redactHeaders(
        _ headers: [String: String],
        reveal: Bool
    ) -> (map: [String: String], redacted: [String]) {
        guard !reveal else { return (headers, []) }
        let sensitive: Set<String> = ["authorization", "cookie", "set-cookie", "proxy-authorization"]
        var map = headers
        var redacted: [String] = []
        for key in headers.keys where sensitive.contains(key.lowercased()) {
            map[key] = "<redacted>"
            redacted.append(key)
        }
        return (map, redacted.sorted())
    }
}
