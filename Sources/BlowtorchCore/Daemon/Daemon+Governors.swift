import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Refractory and flue helpers — policy, downloads, request control.
extension Daemon {
    // MARK: - Refractory / Flue helpers

    func refractoryFailure(
        url: URL,
        userAgent: String?,
        allow: Set<String>,
        ignoreRobots: Bool
    ) async -> JSONObject? {
        if DownloadPolicy.denied(url: url, contentType: nil, allow: allow) {
            let ext = url.pathExtension.lowercased()
            return Wire.failure(
                .downloadDenied,
                message: "refusing to download \(url.lastPathComponent)",
                hint: "pass --allow-download \(ext.isEmpty ? "<ext>" : ext) or use bt fetch"
            )
        }
        if !ignoreRobots, configStore.config.respectRobots {
            if await robots.allows(url, userAgent: userAgent) == false {
                return Wire.failure(
                    .robotsDisallowed,
                    message: "robots.txt disallows \(url.path.isEmpty ? "/" : url.path)",
                    hint: "pass --ignore-robots for a page you own"
                )
            }
        }
        if let host = url.host {
            await hostLimiter.wait(host: host)
        }
        return nil
    }

    func downloadAllow(_ request: WireRequest) -> Set<String> {
        var allow = Set(configStore.config.downloadAllow.map { DownloadPolicy.normalizeExtension($0) })
        for value in request.options["allow_download"]?.arrayValue ?? [] {
            if let text = value.stringValue {
                allow.insert(DownloadPolicy.normalizeExtension(text))
            }
        }
        return allow
    }

    func flueMocks(_ request: WireRequest) -> [FlueMock] {
        (request.options["mocks"]?.arrayValue ?? []).compactMap { value in
            guard let object = value.objectValue,
                  let pattern = object["pattern"]?.stringValue,
                  let path = object["path"]?.stringValue
            else { return nil }
            return FlueMock(pattern: pattern, path: path)
        }
    }

    func flueBlocks(_ request: WireRequest) -> [String] {
        if let list = request.options["block"]?.arrayValue {
            return list.compactMap(\.stringValue)
        }
        if let single = request.options["block"]?.stringValue {
            return [single]
        }
        return []
    }

    func flueHeaders(_ request: WireRequest) -> [String: String] {
        (request.options["headers"]?.objectValue ?? [:]).compactMapValues(\.stringValue)
    }

    func mockHTML(for url: URL, request: WireRequest, session: TorchSession? = nil) -> String? {
        var mocks = flueMocks(request)
        if let session { mocks.append(contentsOf: session.flueMocks) }
        for mock in mocks where Flue.matches(url, pattern: mock.pattern) {
            if let text = try? String(contentsOfFile: mock.path, encoding: .utf8) {
                return text
            }
        }
        return nil
    }

    func configureFlue(_ session: TorchSession, request: WireRequest, url: URL) async {
        session.flueMocks = flueMocks(request)
        session.flueHeaders = flueHeaders(request)
        session.downloadAllow = downloadAllow(request)
        session.ignoreRobots = request.options["ignore_robots"]?.boolValue ?? false
        for pattern in flueBlocks(request) {
            let json = Flue.blockRuleJSON(pattern: pattern)
            if await session.applyBlockRule(json) == false {
                log.warn("flue: could not compile block rule '\(pattern)'")
            }
        }
    }

    func responseBytes(_ headers: [String: String]) -> Int {
        for (key, value) in headers where key.lowercased() == "content-length" {
            return Int(value) ?? 0
        }
        return 0
    }
}
