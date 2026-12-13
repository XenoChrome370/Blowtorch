import AppKit
import BlowtorchProtocol
import CryptoKit
import Darwin
import Foundation
import WebKit

/// Solder — weld a page into an offline bundle.
extension Daemon {
    // MARK: - Solder

    func solder(_ request: WireRequest) async -> JSONObject {
        switch requireSession(request, verb: "solder") {
        case .failure(let response):
            return response
        case .found(let session):
            let html = await session.documentHTML()
            guard !html.isEmpty else {
                return Wire.failure(.pageFailure, message: "the page has no document to weld")
            }
            guard let base = session.webView.url ?? session.currentURL else {
                return Wire.failure(.pageFailure, message: "the session has no current URL")
            }

            let cookies = await session.allCookies()
            let userAgent = session.userAgent
            let extraHeaders = session.nozzle?.headers ?? [:]
            let urlSession: URLSession
            if let proxy = session.nozzle?.proxy,
               let proxyURL = URL(string: proxy),
               let host = proxyURL.host
            {
                let configuration = URLSessionConfiguration.ephemeral
                let port = proxyURL.port ?? 8080
                configuration.connectionProxyDictionary = [
                    "HTTPEnable": true,
                    "HTTPProxy": host,
                    "HTTPPort": port,
                    "HTTPSEnable": true,
                    "HTTPSProxy": host,
                    "HTTPSPort": port,
                ]
                urlSession = URLSession(configuration: configuration)
            } else {
                urlSession = .shared
            }
            let fetcher: Solder.Fetcher = { url in
                var urlRequest = URLRequest(url: url)
                urlRequest.timeoutInterval = 10
                if let userAgent {
                    urlRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                }
                if let header = CookieJar.cookieHeader(for: url, cookies: cookies) {
                    urlRequest.setValue(header, forHTTPHeaderField: "Cookie")
                }
                for (name, value) in extraHeaders where urlRequest.value(forHTTPHeaderField: name) == nil {
                    urlRequest.setValue(value, forHTTPHeaderField: name)
                }
                guard let (data, response) = try? await urlSession.data(for: urlRequest) else {
                    return nil
                }
                let contentType = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")
                return SolderFetched(data: data, contentType: contentType)
            }

            let outcome = await Solder.bundle(
                html: html,
                baseURL: base,
                title: session.title,
                fetcher: fetcher
            )

            let target: URL
            if let raw = request.options["to"]?.stringValue, !raw.isEmpty {
                target = URL(fileURLWithPath: raw, isDirectory: true)
            } else {
                let suffix = String(outcome.manifest.sha256.prefix(12))
                target = paths.bundlesDirectory.appendingPathComponent("\(session.id)-\(suffix)", isDirectory: true)
            }
            let htmlURL = target.appendingPathComponent("index.html")
            let manifestURL = target.appendingPathComponent("manifest.json")

            do {
                let manager = FileManager.default
                try manager.createDirectory(at: target, withIntermediateDirectories: true)
                try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
                try Data(outcome.html.utf8).write(to: htmlURL, options: .atomic)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                var manifest = try encoder.encode(outcome.manifest)
                manifest.append(0x0A)
                try manifest.write(to: manifestURL, options: .atomic)
                for file in [htmlURL, manifestURL] {
                    try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                }
            } catch {
                return Wire.failure(
                    .internalError,
                    message: "could not write \(target.path): \(error.localizedDescription)"
                )
            }

            let assets = outcome.manifest.assets
            ash.append([
                "event": .string("solder"),
                "session": .string(session.id),
                "nozzle": .string(session.nozzleName),
                "assets": .int(assets.count),
                "sha256": .string(outcome.manifest.sha256),
            ])
            return Wire.success([
                "session": .string(session.id),
                "path": .string(target.path),
                "html_path": .string(htmlURL.path),
                "manifest_path": .string(manifestURL.path),
                "url": .string(base.absoluteString),
                "title": .string(session.title),
                "sha256": .string(outcome.manifest.sha256),
                "bytes": .int(outcome.html.utf8.count),
                "assets": .int(assets.count),
                "inlined": .int(assets.filter { $0.status == "inlined" }.count),
                "external": .int(assets.filter { $0.status == "external" }.count),
                "failed": .int(assets.filter { $0.status == "failed" }.count),
            ])
        }
    }
}
