import Foundation

/// A parsed `robots.txt`. Rules from every group that matches one of the
/// caller's user-agent tokens are merged; the longest matching path rule wins,
/// and a tie allows (the common Google convention).
public struct RobotsRules: Equatable, Sendable {
    private struct Rule: Equatable, Sendable {
        var allow: Bool
        var pattern: String
    }

    private var rules: [Rule]
    public var crawlDelay: Double?

    public init(text: String, userAgents: [String]) {
        let tokens = userAgents.map { $0.lowercased() }.filter { !$0.isEmpty }
        var specificRules: [Rule] = []
        var wildcardRules: [Rule] = []
        var specificDelay: Double?
        var wildcardDelay: Double?

        // Each group is one or more User-agent lines followed by rules.
        var agents: [String] = []
        var groupRules: [Rule] = []
        var groupDelay: Double?

        func finishGroup() {
            defer {
                agents.removeAll()
                groupRules.removeAll()
                groupDelay = nil
            }
            guard !groupRules.isEmpty || !agents.isEmpty else { return }
            let loweredAgents = agents.map { $0.lowercased() }
            let isSpecific = loweredAgents.contains { $0 != "*" }
            let matches = isSpecific
                ? loweredAgents.contains { agent in
                    tokens.contains { $0 == agent || $0.hasPrefix(agent) }
                }
                : loweredAgents.contains { $0 == "*" }
            guard matches else { return }
            if isSpecific {
                specificRules.append(contentsOf: groupRules)
                if let groupDelay { specificDelay = groupDelay }
            } else {
                wildcardRules.append(contentsOf: groupRules)
                if let groupDelay { wildcardDelay = groupDelay }
            }
        }

        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine
            if let hash = line.firstIndex(of: "#") {
                line = String(line[..<hash])
            }
            line = line.trimmingCharacters(in: .whitespaces)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "user-agent":
                if !groupRules.isEmpty {
                    finishGroup()
                }
                agents.append(value)
            case "disallow":
                guard !value.isEmpty else { continue }
                groupRules.append(Rule(allow: false, pattern: value))
            case "allow":
                guard !value.isEmpty else { continue }
                groupRules.append(Rule(allow: true, pattern: value))
            case "crawl-delay":
                if let number = Double(value) { groupDelay = number }
            default:
                continue
            }
        }
        finishGroup()

        // A specific group replaces the wildcard group for that crawler.
        if !specificRules.isEmpty {
            self.rules = specificRules
            self.crawlDelay = specificDelay
        } else {
            self.rules = wildcardRules
            self.crawlDelay = wildcardDelay
        }
    }

    public var isEmpty: Bool { rules.isEmpty }

    /// Whether `path` (including any query string) may be fetched.
    public func allows(_ path: String) -> Bool {
        let target = path.isEmpty ? "/" : path
        var best: Rule?
        for rule in rules {
            guard Self.matches(rule.pattern, path: target) else { continue }
            if let current = best {
                if rule.pattern.count > current.pattern.count {
                    best = rule
                } else if rule.pattern.count == current.pattern.count, rule.allow {
                    best = rule
                }
            } else {
                best = rule
            }
        }
        return best?.allow ?? true
    }

    /// robots.txt patterns are prefixes with `*` wildcards and an optional `$`
    /// end anchor.
    static func matches(_ pattern: String, path: String) -> Bool {
        var text = pattern
        var anchored = false
        if text.hasSuffix("$") {
            anchored = true
            text.removeLast()
        }
        var regex = "^"
        for character in text {
            if character == "*" {
                regex += ".*"
            } else {
                regex += NSRegularExpression.escapedPattern(for: String(character))
            }
        }
        if anchored { regex += "$" }
        guard let expression = try? NSRegularExpression(pattern: regex) else { return false }
        let range = NSRange(path.startIndex..., in: path)
        return expression.firstMatch(in: path, options: [], range: range) != nil
    }
}

/// Fetches and caches `robots.txt` per host. A missing or unparseable file
/// allows everything, matching how every browser behaves.
@MainActor
public final class RobotsCache {
    public static let shared = RobotsCache()

    private struct Entry {
        var rules: RobotsRules?
        var fetchedAt: Date
    }

    private var entries: [String: Entry] = [:]
    private let ttl: TimeInterval = 3600
    private let maxHosts = 512
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func allows(_ url: URL, userAgent: String?) async -> Bool {
        guard let rules = await rules(for: url, userAgent: userAgent) else { return true }
        var path = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty { path += "?" + query }
        return rules.allows(path)
    }

    public func rules(for url: URL, userAgent: String?) async -> RobotsRules? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty
        else { return nil }

        if let entry = entries[host], Date().timeIntervalSince(entry.fetchedAt) < ttl {
            return entry.rules
        }

        let rules = await fetch(host: host, scheme: scheme, userAgent: userAgent)
        if entries[host] == nil, entries.count >= maxHosts,
           let oldest = entries.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key
        {
            entries.removeValue(forKey: oldest)
        }
        entries[host] = Entry(rules: rules, fetchedAt: Date())
        return rules
    }

    private func fetch(host: String, scheme: String, userAgent: String?) async -> RobotsRules? {
        guard let url = URL(string: "\(scheme)://\(host)/robots.txt") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        if let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        return RobotsRules(text: text, userAgents: userAgent.map { [$0] } ?? [])
    }

    /// Forget cached rules; used by tests and `bt fume`.
    public func reset() {
        entries.removeAll()
    }
}
