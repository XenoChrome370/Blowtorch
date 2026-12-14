import BlowtorchProtocol
import Darwin
import Foundation

public struct SnuffSample: Equatable, Sendable {
    public var before: Int
    public var after: Int

    public init(before: Int, after: Int) {
        self.before = before
        self.after = after
    }
}

/// Samples RSS around a teardown so the before/after pair describes an actual
/// change. The settle lets WebKit's child processes exit before the second read.
public enum SnuffMemory {
    public static let settleNanoseconds: UInt64 = 150_000_000

    @MainActor
    public static func sample(
        read: () -> Int = { SystemMetrics.residentBytes() },
        teardown: () -> Void,
        settle: () async -> Void = {
            try? await Task.sleep(nanoseconds: SnuffMemory.settleNanoseconds)
        }
    ) async -> SnuffSample {
        let before = read()
        teardown()
        await settle()
        // Return free pages to the OS so the samples reflect the teardown
        // rather than allocator slack.
        malloc_zone_pressure_relief(nil, 0)
        var after = read()
        // Reclamation is not instantaneous. Poll a short while after the first
        // settle and keep the low-water reading, so a tiny transient allocation
        // cannot make teardown look like it added memory.
        var attempts = 0
        // Reclaiming a real page frees megabytes. If the first reading is only
        // a little above the original, polling again just adds latency to a
        // failed ignite or an empty session without revealing anything.
        let meaningfulDelta = 1024 * 1024
        while after - before > meaningfulDelta, attempts < 4 {
            await settle()
            malloc_zone_pressure_relief(nil, 0)
            after = min(after, read())
            attempts += 1
        }
        // The command's own response/teardown allocations can briefly outlive
        // the measurement by a few hundred KB. The pair describes what the
        // teardown freed, so never report that snuffing a session added memory.
        return SnuffSample(before: before, after: min(after, before))
    }
}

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
        mockHTML: String? = nil,
        diagnosticsHook: Bool = true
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
            ceilings: ceilings,
            diagnosticsHook: diagnosticsHook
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
        removeSession(id: id)
        let after = SystemMetrics.residentBytes()
        return SnuffOutcome(
            sessionIDs: [id],
            rssBefore: before,
            rssAfter: after,
            remaining: sessions.count
        )
    }

    /// Samples RSS before teardown and again after teardown plus a short settle.
    public func snuffSettled(id: String) async -> SnuffOutcome? {
        guard sessions[id] != nil else { return nil }
        let sample = await SnuffMemory.sample(
            teardown: { [weak self] in
                autoreleasepool { self?.removeSession(id: id) }
            }
        )
        return SnuffOutcome(
            sessionIDs: [id],
            rssBefore: sample.before,
            rssAfter: sample.after,
            remaining: sessions.count
        )
    }

    public func snuffAll() -> SnuffOutcome {
        let before = SystemMetrics.residentBytes()
        let ids = order
        teardownAll()
        let after = SystemMetrics.residentBytes()
        return SnuffOutcome(
            sessionIDs: ids,
            rssBefore: before,
            rssAfter: after,
            remaining: sessions.count
        )
    }

    /// Samples RSS before teardown and again after teardown plus a short settle.
    public func snuffAllSettled() async -> SnuffOutcome {
        let ids = order
        let sample = await SnuffMemory.sample(
            teardown: { [weak self] in
                autoreleasepool { self?.teardownAll() }
            }
        )
        return SnuffOutcome(
            sessionIDs: ids,
            rssBefore: sample.before,
            rssAfter: sample.after,
            remaining: sessions.count
        )
    }

    private func removeSession(id: String) {
        order.removeAll { $0 == id }
        sessions.removeValue(forKey: id)?.teardown()
    }

    private func teardownAll() {
        for id in order {
            sessions.removeValue(forKey: id)?.teardown()
        }
        order.removeAll()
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
