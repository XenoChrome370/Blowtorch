import CryptoKit
import Foundation

/// One asset considered while welding a page into an offline bundle.
public struct SolderAsset: Codable, Equatable, Sendable {
    public var url: String
    public var kind: String
    /// `inlined`, `external`, or `failed`.
    public var status: String
    public var bytes: Int
    public var sha256: String

    public init(url: String, kind: String, status: String, bytes: Int = 0, sha256: String = "") {
        self.url = url
        self.kind = kind
        self.status = status
        self.bytes = bytes
        self.sha256 = sha256
    }
}

/// The deterministic `manifest.json` next to `index.html`. No timestamps, sorted
/// assets, sorted keys: two runs over the same page diff to nothing.
public struct SolderManifest: Codable, Equatable, Sendable {
    public var version: Int
    public var url: String
    public var title: String
    public var sha256: String
    public var assets: [SolderAsset]

    public init(
        version: Int = 1,
        url: String,
        title: String,
        sha256: String,
        assets: [SolderAsset]
    ) {
        self.version = version
        self.url = url
        self.title = title
        self.sha256 = sha256
        self.assets = assets
    }
}

public struct SolderFetched: Sendable {
    public var data: Data
    public var contentType: String?

    public init(data: Data, contentType: String? = nil) {
        self.data = data
        self.contentType = contentType
    }
}

/// Welds a live page's HTML into one self-contained file. The builder is pure
/// and injectable so it can be tested without a network.
public enum Solder {
    public typealias Fetcher = (URL) async -> SolderFetched?

    public struct Outcome: Sendable {
        public var html: String
        public var manifest: SolderManifest

        public init(html: String, manifest: SolderManifest) {
            self.html = html
            self.manifest = manifest
        }
    }

    public static func bundle(
        html: String,
        baseURL: URL,
        title: String,
        fetcher: Fetcher
    ) async -> Outcome {
        let recorder = Recorder()
        var output = html

        output = await rewriteCaptures(
            in: output,
            pattern: #"(?is)(<style\b[^>]*>)(.*?)(</style>)"#,
            capture: 2
        ) { css in
            await inlineCSSURLs(css, base: baseURL, fetcher: fetcher, recorder: recorder)
        }

        output = await rewriteTags(
            in: output,
            pattern: #"(?is)<link\b[^>]*>"#
        ) { tag in
            let attributes = attributes(of: tag)
            guard let href = attributes["href"],
                  let resolved = resolve(href, base: baseURL)
            else { return tag }
            let rel = (attributes["rel"] ?? "").lowercased()
            if rel.contains("stylesheet") {
                guard let css = await inlineStylesheet(resolved, fetcher: fetcher, recorder: recorder) else {
                    return tag
                }
                return "<style data-bt-href=\"\(escapeAttribute(resolved.absoluteString))\">\(css)</style>"
            }
            if rel.contains("icon") {
                guard let uri = await inlineAsset(resolved, kind: "image", fetcher: fetcher, recorder: recorder) else {
                    return tag
                }
                return setAttribute("href", value: uri, in: tag)
            }
            return tag
        }

        output = await rewriteTags(
            in: output,
            pattern: #"(?is)<script\b[^>]*\bsrc\s*=\s*("[^"]*"|'[^']*'|[^\s>]+)[^>]*>\s*</script>"#
        ) { tag in
            let attributes = attributes(of: tag)
            guard let src = attributes["src"],
                  let resolved = resolve(src, base: baseURL)
            else { return tag }
            guard let fetched = await fetcher(resolved) else {
                recorder.record(resolved, kind: "script", status: "failed")
                return tag
            }
            recorder.record(resolved, kind: "script", status: "inlined", data: fetched.data)
            let body = String(data: fetched.data, encoding: .utf8) ?? ""
            return "<script>\(body)</script>"
        }

        output = await inlineTagSource(
            in: output,
            tag: "img",
            attribute: "src",
            kind: "image",
            baseURL: baseURL,
            fetcher: fetcher,
            recorder: recorder
        )

        output = await inlineTagSource(
            in: output,
            tag: "source",
            attribute: "src",
            kind: "image",
            baseURL: baseURL,
            fetcher: fetcher,
            recorder: recorder
        )

        let hash = ContentHash.hex(output)
        let manifest = SolderManifest(
            url: baseURL.absoluteString,
            title: title,
            sha256: hash,
            assets: recorder.sorted()
        )
        return Outcome(html: output, manifest: manifest)
    }

    // MARK: - Tag rewriting

    private static func inlineTagSource(
        in html: String,
        tag: String,
        attribute: String,
        kind: String,
        baseURL: URL,
        fetcher: Fetcher,
        recorder: Recorder
    ) async -> String {
        await rewriteTags(
            in: html,
            pattern: "(?is)<\(tag)\\b[^>]*>"
        ) { raw in
            let values = attributes(of: raw)
            guard let source = values[attribute],
                  let resolved = resolve(source, base: baseURL)
            else { return raw }
            guard let uri = await inlineAsset(resolved, kind: kind, fetcher: fetcher, recorder: recorder) else {
                return raw
            }
            return setAttribute(attribute, value: uri, in: raw)
        }
    }

    /// Runs `transform` over every full match and replaces the whole match.
    private static func rewriteTags(
        in html: String,
        pattern: String,
        transform: (String) async -> String
    ) async -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return html }
        let source = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return html }

        var output = ""
        var cursor = 0
        for match in matches {
            let range = match.range
            guard range.location >= cursor else { continue }
            output += source.substring(with: NSRange(location: cursor, length: range.location - cursor))
            output += await transform(source.substring(with: range))
            cursor = range.location + range.length
        }
        output += source.substring(from: cursor)
        return output
    }

    /// Replaces one capture group inside each match with an async transform of
    /// the captured text.
    private static func rewriteCaptures(
        in html: String,
        pattern: String,
        capture: Int,
        transform: (String) async -> String
    ) async -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return html }
        let source = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return html }

        var output = ""
        var cursor = 0
        for match in matches {
            let whole = match.range
            let inner = match.range(at: capture)
            guard whole.location >= cursor, inner.location != NSNotFound else { continue }
            output += source.substring(with: NSRange(location: cursor, length: whole.location - cursor))
            output += source.substring(with: NSRange(location: whole.location, length: inner.location - whole.location))
            output += await transform(source.substring(with: inner))
            let tailStart = inner.location + inner.length
            output += source.substring(
                with: NSRange(location: tailStart, length: whole.location + whole.length - tailStart)
            )
            cursor = whole.location + whole.length
        }
        output += source.substring(from: cursor)
        return output
    }

    // MARK: - Assets

    private static func inlineStylesheet(
        _ url: URL,
        fetcher: Fetcher,
        recorder: Recorder
    ) async -> String? {
        guard let fetched = await fetcher(url) else {
            recorder.record(url, kind: "stylesheet", status: "failed")
            return nil
        }
        recorder.record(url, kind: "stylesheet", status: "inlined", data: fetched.data)
        guard let css = String(data: fetched.data, encoding: .utf8) else { return "" }
        return await inlineCSSURLs(css, base: url, fetcher: fetcher, recorder: recorder)
    }

    private static func inlineAsset(
        _ url: URL,
        kind: String,
        fetcher: Fetcher,
        recorder: Recorder
    ) async -> String? {
        guard let fetched = await fetcher(url) else {
            recorder.record(url, kind: kind, status: "failed")
            return nil
        }
        let type = contentType(declared: fetched.contentType, url: url)
        recorder.record(url, kind: kind, status: "inlined", data: fetched.data)
        return "data:\(type);base64,\(fetched.data.base64EncodedString())"
    }

    private static func inlineCSSURLs(
        _ css: String,
        base: URL,
        fetcher: Fetcher,
        recorder: Recorder
    ) async -> String {
        let pattern = #"url\(\s*(?:"([^"]*)"|'([^']*)'|([^)'"\s]+))\s*\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return css
        }
        let source = css as NSString
        let matches = regex.matches(in: css, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return css }

        var output = ""
        var cursor = 0
        for match in matches {
            let whole = match.range
            guard whole.location >= cursor else { continue }
            var reference = ""
            for group in 1...3 {
                let range = match.range(at: group)
                if range.location != NSNotFound {
                    reference = source.substring(with: range)
                    break
                }
            }
            output += source.substring(with: NSRange(location: cursor, length: whole.location - cursor))
            if let resolved = resolve(reference, base: base),
               let uri = await inlineAsset(
                   resolved,
                   kind: assetKind(for: resolved),
                   fetcher: fetcher,
                   recorder: recorder
               )
            {
                output += "url(\"\(uri)\")"
            } else {
                output += source.substring(with: whole)
            }
            cursor = whole.location + whole.length
        }
        output += source.substring(from: cursor)
        return output
    }

    // MARK: - Attributes

    static func attributes(of tag: String) -> [String: String] {
        let pattern = #"([A-Za-z_:][-A-Za-z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [:] }
        let source = tag as NSString
        var result: [String: String] = [:]
        for match in regex.matches(in: tag, range: NSRange(location: 0, length: source.length)) {
            let name = source.substring(with: match.range(at: 1)).lowercased()
            for group in 2...4 {
                let range = match.range(at: group)
                if range.location != NSNotFound {
                    result[name] = unescape(source.substring(with: range))
                    break
                }
            }
        }
        return result
    }

    static func setAttribute(_ name: String, value: String, in tag: String) -> String {
        let escaped = escapeAttribute(value)
        let pattern = "(?is)(\\b\(NSRegularExpression.escapedPattern(for: name))\\s*=\\s*)(\"[^\"]*\"|'[^']*'|[^\\s>]+)"
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length))
        {
            let source = tag as NSString
            let prefix = source.substring(with: match.range(at: 1))
            return source.replacingCharacters(in: match.range, with: "\(prefix)\"\(escaped)\"")
        }
        guard let closing = tag.lastIndex(of: ">") else { return tag }
        return String(tag[..<closing]) + " \(name)=\"\(escaped)\"" + String(tag[closing...])
    }

    static func resolve(_ raw: String, base: URL) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()
        for prefix in ["data:", "#", "mailto:", "javascript:", "tel:", "about:"] where lowered.hasPrefix(prefix) {
            return nil
        }
        return URL(string: trimmed, relativeTo: base)?.absoluteURL
    }

    static func contentType(declared: String?, url: URL) -> String {
        if let declared {
            let value = declared.split(separator: ";").first.map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !value.isEmpty { return value.lowercased() }
        }
        switch url.pathExtension.lowercased() {
        case "css": return "text/css"
        case "js", "mjs": return "text/javascript"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "json": return "application/json"
        default: return "application/octet-stream"
        }
    }

    static func assetKind(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "css": return "stylesheet"
        case "woff", "woff2", "ttf", "otf", "eot": return "font"
        case "png", "jpg", "jpeg", "gif", "webp", "svg", "ico", "avif": return "image"
        case "js", "mjs": return "script"
        default: return "other"
        }
    }

    private static func escapeAttribute(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func unescape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    // MARK: - Recorder

    private final class Recorder {
        private var assets: [String: SolderAsset] = [:]

        func record(_ url: URL, kind: String, status: String, data: Data? = nil) {
            let key = url.absoluteString
            // An `inlined` result always wins over a later failure and vice versa.
            if let existing = assets[key], existing.status == "inlined" { return }
            let digest = data.map { ContentHash.hex($0) } ?? ""
            assets[key] = SolderAsset(
                url: key,
                kind: kind,
                status: status,
                bytes: data?.count ?? 0,
                sha256: digest
            )
        }

        func sorted() -> [SolderAsset] {
            assets.values.sorted { $0.url < $1.url }
        }
    }
}
