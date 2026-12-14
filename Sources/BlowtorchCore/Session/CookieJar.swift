import BlowtorchProtocol
import Foundation
import WebKit

/// Async wrappers over `WKHTTPCookieStore`. Cookies belong to a nozzle's data
/// store, so repairing a login writes to the identity the session burns through.
public enum CookieJar {
    @MainActor
    public static func all(in store: WKWebsiteDataStore) async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            store.httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    @MainActor
    public static func set(_ cookie: HTTPCookie, in store: WKWebsiteDataStore) async {
        await withCheckedContinuation { continuation in
            store.httpCookieStore.setCookie(cookie) {
                continuation.resume()
            }
        }
    }

    @MainActor
    public static func delete(_ cookie: HTTPCookie, in store: WKWebsiteDataStore) async {
        await withCheckedContinuation { continuation in
            store.httpCookieStore.delete(cookie) {
                continuation.resume()
            }
        }
    }

    public static func matches(_ cookie: HTTPCookie, url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        var domain = cookie.domain.lowercased()
        if domain.hasPrefix(".") { domain.removeFirst() }
        guard !domain.isEmpty else { return false }
        let hostMatches = host == domain || host.hasSuffix("." + domain)
        guard hostMatches else { return false }
        guard cookie.isSecure == false || url.scheme?.lowercased() == "https" else { return false }
        let path = url.path.isEmpty ? "/" : url.path
        let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
        return path == cookiePath || path.hasPrefix(cookiePath)
    }

    public static func cookieHeader(for url: URL, cookies: [HTTPCookie]) -> String? {
        let matching = cookies.filter { matches($0, url: url) }
        guard !matching.isEmpty else { return nil }
        return matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    public static func json(_ cookie: HTTPCookie) -> JSONObject {
        var object: JSONObject = [
            "name": .string(cookie.name),
            "value": .string(cookie.value),
            "domain": .string(cookie.domain),
            "path": .string(cookie.path),
            "secure": .bool(cookie.isSecure),
            "http_only": .bool(cookie.isHTTPOnly),
            "session_only": .bool(cookie.isSessionOnly),
        ]
        if let expires = cookie.expiresDate {
            object["expires_at"] = .double(expires.timeIntervalSince1970)
        } else {
            object["expires_at"] = .null
        }
        return object
    }
}
