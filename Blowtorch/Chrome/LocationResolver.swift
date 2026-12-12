import Foundation

/// Unified location-bar resolver: URL, then search.
enum LocationResolver {
    static var searchTemplate: String {
        let raw = UserDefaults.standard.string(forKey: "blowtorch.searchEngine")
            ?? SearchEngine.google.rawValue
        return (SearchEngine(rawValue: raw) ?? .google).template
    }

    enum Destination: Equatable {
        case startPage
        case url(URL)
    }

    static func resolve(_ raw: String) -> Destination {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || isInternalNewTab(trimmed) {
            return .startPage
        }

        if looksLikeURL(trimmed) {
            if trimmed.contains("://") {
                // `javascript:` and `file:` contain `://` but must not navigate.
                if let url = URL(string: trimmed), isWebURL(url) {
                    return .url(url)
                }
            } else if let url = synthesizedURL(for: trimmed) {
                return .url(url)
            }
        }

        let encoded = percentEncodeQuery(trimmed)
        let filled = searchTemplate.replacingOccurrences(of: "{}", with: encoded)
        if let url = URL(string: filled) {
            return .url(url)
        }
        // Last resort: still try to open something rather than crash.
        return .startPage
    }

    /// Never hand custom schemes to Launch Services / the location bar.
    /// Idle omnibox matches Chrome: omit default `https://` noise, keep the rest intact.
    static func displayString(for url: URL?) -> String {
        let parts = displayParts(for: url)
        return parts.host + parts.path
    }

    /// Chrome dims the path while keeping the host readable.
    static func displayParts(for url: URL?) -> (host: String, path: String) {
        guard let url else { return ("", "") }
        if url.scheme == "about" { return ("", "") }

        var host = url.host ?? ""
        if let port = url.port {
            host += ":\(port)"
        }
        if host.isEmpty {
            var text = url.absoluteString
            if text.hasPrefix("https://") {
                text.removeFirst("https://".count)
            } else if text.hasPrefix("http://") {
                text.removeFirst("http://".count)
            }
            return (text, "")
        }

        var path = url.path
        if path == "/" { path = "" }
        if let query = url.query, !query.isEmpty {
            path += "?\(query)"
        }
        if let fragment = url.fragment, !fragment.isEmpty {
            path += "#\(fragment)"
        }
        return (host, path)
    }

    /// Focused omnibox shows the full URL so copy/paste stays accurate.
    static func editingString(for url: URL?) -> String {
        guard let url else { return "" }
        if url.scheme == "about" { return "" }
        return url.absoluteString
    }

    private static func isInternalNewTab(_ s: String) -> Bool {
        let lower = s.lowercased()
        return lower == "about:blank"
            || lower == "about:newtab"
            || lower.hasPrefix("blowtorch:")
    }

    private static func isWebURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
    }

    /// Bare hosts get a scheme. Loopback and private ranges stay on `http` so a
    /// router at `192.168.1.1` is not sent to search or to TLS.
    private static func synthesizedURL(for trimmed: String) -> URL? {
        let host = navigationHost(trimmed)
        let scheme = prefersInsecureHTTP(host) ? "http://" : "https://"
        let body: String
        if trimmed.hasPrefix("[") {
            body = trimmed
        } else if isIPv6(host) {
            let rest = String(trimmed.dropFirst(host.count))
            body = "[\(host)]\(rest)"
        } else {
            body = trimmed
        }
        guard let url = URL(string: scheme + body), isWebURL(url) else { return nil }
        return url
    }

    private static func looksLikeURL(_ s: String) -> Bool {
        if s.contains(" ") || s.contains("\t") { return false }
        if s.contains("://") { return true }

        let lower = s.lowercased()
        if lower == "localhost" || lower.hasPrefix("localhost:") || lower.hasPrefix("localhost/") {
            return true
        }

        let host = navigationHost(s)
        if host.isEmpty { return false }
        if isIPv4(host) || isIPv6(host) { return true }
        if host.hasPrefix(".") || host.hasSuffix(".") || !host.contains(".") {
            return false
        }

        // Require a plausible TLD (letters) so "3.14" becomes a search.
        let labels = host.split(separator: ".")
        guard labels.count >= 2,
              let tld = labels.last,
              tld.count >= 2,
              tld.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) })
        else {
            return false
        }
        return true
    }

    /// Host without a path. Bracketed IPv6 keeps the address inside `[]`.
    private static func navigationHost(_ s: String) -> String {
        let withoutPath = s.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? s
        if withoutPath.hasPrefix("[") {
            guard let end = withoutPath.firstIndex(of: "]") else { return "" }
            let start = withoutPath.index(after: withoutPath.startIndex)
            guard start < end else { return "" }
            return String(withoutPath[start..<end])
        }
        if isIPv6(withoutPath) {
            return withoutPath
        }
        return withoutPath.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? withoutPath
    }

    private static func prefersInsecureHTTP(_ host: String) -> Bool {
        let host = host.lowercased()
        if host == "localhost" || host.hasSuffix(".localhost") {
            return true
        }
        if isIPv6(host) {
            return host == "::1" || host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd")
        }
        guard isIPv4(host) else { return false }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 127 || parts[0] == 10 || parts[0] == 0 { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        if parts[0] == 169 && parts[1] == 254 { return true }
        return false
    }

    private static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(part), (0...255).contains(value) else {
                return false
            }
            return true
        }
    }

    private static func isIPv6(_ host: String) -> Bool {
        guard host.contains(":"), !host.contains(":::") else { return false }
        let collapsed = host.components(separatedBy: "::")
        if collapsed.count > 2 { return false }
        let groups = host.split(separator: ":", omittingEmptySubsequences: true)
        if groups.count > 8 { return false }
        if collapsed.count == 1 && groups.count != 8 { return false }
        return groups.allSatisfy { group in
            (1...4).contains(group.count) && group.allSatisfy(\.isHexDigit)
        }
    }

    /// Encode `&`, `+`, `=`, `?`, spaces, and the rest of the query.
    private static func percentEncodeQuery(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
