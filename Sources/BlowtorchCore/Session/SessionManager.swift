import BlowtorchProtocol
import Foundation

public struct SnuffOutcome: Equatable, Sendable {
    public var sessionIDs: [String]
    public var rssBefore: Int
    public var rssAfter: Int
    public var remaining: Int

    public var jsonObject: JSONObject {
        [
            "snuffed": .array(sessionIDs.map(JSONValue.string)),
            "rss_before": .int(rssBefore),
            "rss_after": .int(rssAfter),
            "pages_surviving": .int(remaining),
        ]
    }
}

/// The daemon's process pool is shared; this manager owns only the off-screen
/// page hosts and their stable session ids.
@MainActor
public final class SessionManager {
    private var sessions: [String: TorchSession] = [:]
    private var order: [String] = []
    private(set) var lastTextMs: Int?

    public init() {}

    public var count: Int { sessions.count }

    public var isEmpty: Bool { sessions.isEmpty }

    public func ignite(
        url: URL,
        privateBrowsing: Bool,
        blockAds: Bool,
        contentRules: ContentRuleStore,
        preheat: Bool,
        timeout: TimeInterval,
        nozzle: NozzleIdentity? = nil,
        nozzleName: String = "default",
        blue: Bool = false,
        ceilings: TemperCeilings = TemperCeilings(),
        mockHTML: String? = nil
    ) async -> IgniteOutcome {
        let id = Self.newID(existing: sessions.keys)
        let session = TorchSession(
            id: id,
            url: url,
            privateBrowsing: privateBrowsing,
            blockAds: blockAds,
            contentRules: contentRules,
            nozzle: nozzle,
            nozzleName: nozzleName,
            blue: blue,
            ceilings: ceilings
        )
        sessions[id] = session
        order.append(id)
        let outcome: IgniteOutcome
        if let mockHTML {
            await session.loadHTML(mockHTML, baseURL: url, timeout: timeout)
            outcome = session.outcome
        } else {
            outcome = await session.load(url, timeout: timeout, preheat: preheat)
        }
        lastTextMs = outcome.timing.textMs
        return outcome
    }

    public func snuff(id: String) -> SnuffOutcome? {
        guard sessions[id] != nil else { return nil }
        let before = SystemMetrics.residentBytes()
        order.removeAll { $0 == id }
        if let session = sessions.removeValue(forKey: id) {
            session.teardown()
        }
        let after = SystemMetrics.residentBytes()
        return SnuffOutcome(
            sessionIDs: [id],
            rssBefore: before,
            rssAfter: after,
            remaining: sessions.count
        )
    }

    public func snuffAll() -> SnuffOutcome {
        let before = SystemMetrics.residentBytes()
        let ids = order
        for id in ids {
            sessions.removeValue(forKey: id)?.teardown()
        }
        order.removeAll()
        let after = SystemMetrics.residentBytes()
        return SnuffOutcome(
            sessionIDs: ids,
            rssBefore: before,
            rssAfter: after,
            remaining: sessions.count
        )
    }

    public func summaries() -> [JSONObject] {
        order.compactMap { sessions[$0]?.summary }
    }

    public func session(id: String) -> TorchSession? { sessions[id] }

    public func session(forNozzle name: String) -> TorchSession? {
        order.compactMap { sessions[$0] }.first { $0.nozzleName == name }
    }

    public func sessionIDs() -> [String] { order }

    public var allSessions: [TorchSession] { order.compactMap { sessions[$0] } }

    public var newestTextMs: Int? { lastTextMs }

    private static func newID<S: Sequence>(existing: S) -> String where S.Element == String {
        let used = Set(existing)
        while true {
            let candidate = String(format: "%04x", UInt16.random(in: 0...UInt16.max))
            if !used.contains(candidate) { return candidate }
        }
    }
}
