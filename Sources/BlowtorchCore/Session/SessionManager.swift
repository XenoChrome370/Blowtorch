import BlowtorchProtocol
import Darwin
import Foundation

public struct SnuffSample: Equatable, Sendable {
    public enum Stability: String, Sendable {
        case stable
        case unstable
        case unavailable
        case notSampled = "not_sampled"
    }

    public let before: ProcessMemoryReading
    public let immediatelyAfter: ProcessMemoryReading
    public let after: ProcessMemoryReading
    public let readings: [ProcessMemoryReading]
    public let rssStability: Stability
    public let physicalFootprintStability: Stability

    public init(
        before: ProcessMemoryReading,
        immediatelyAfter: ProcessMemoryReading,
        after: ProcessMemoryReading,
        readings: [ProcessMemoryReading],
        rssStability: Stability,
        physicalFootprintStability: Stability
    ) {
        self.before = before
        self.immediatelyAfter = immediatelyAfter
        self.after = after
        self.readings = readings
        self.rssStability = rssStability
        self.physicalFootprintStability = physicalFootprintStability
    }

    public static func immediate(
        before: ProcessMemoryReading,
        after: ProcessMemoryReading
    ) -> SnuffSample {
        SnuffSample(
            before: before,
            immediatelyAfter: after,
            after: after,
            readings: [before, after],
            rssStability: .notSampled,
            physicalFootprintStability: .notSampled
        )
    }

    public var jsonFields: JSONObject {
        var fields = after.jsonFields
        fields.merge([
            "rss_before": ProcessMemoryReading.jsonValue(before.rssBytes),
            "rss_immediately_after": ProcessMemoryReading.jsonValue(immediatelyAfter.rssBytes),
            "rss_after": ProcessMemoryReading.jsonValue(after.rssBytes),
            "rss_net_change_bytes": netChange(before.rssBytes, after.rssBytes),
            "rss_still_resident_bytes": ProcessMemoryReading.jsonValue(after.rssBytes),
            "rss_reclamation_attributable_to_session": .bool(false),
            "rss_stability": .string(rssStability.rawValue),
            "rss_samples_bytes": .array(readings.map {
                ProcessMemoryReading.jsonValue($0.rssBytes)
            }),
            "physical_footprint_before_bytes": ProcessMemoryReading.jsonValue(
                before.physicalFootprintBytes
            ),
            "physical_footprint_immediately_after_bytes": ProcessMemoryReading.jsonValue(
                immediatelyAfter.physicalFootprintBytes
            ),
            "physical_footprint_after_bytes": ProcessMemoryReading.jsonValue(
                after.physicalFootprintBytes
            ),
            "physical_footprint_net_change_bytes": netChange(
                before.physicalFootprintBytes,
                after.physicalFootprintBytes
            ),
            "physical_footprint_still_resident_bytes": ProcessMemoryReading.jsonValue(
                after.physicalFootprintBytes
            ),
            "physical_footprint_reclamation_attributable_to_session": .bool(false),
            "physical_footprint_stability": .string(physicalFootprintStability.rawValue),
            "physical_footprint_samples_bytes": .array(readings.map {
                ProcessMemoryReading.jsonValue($0.physicalFootprintBytes)
            }),
            "daemon_rss_before_bytes": ProcessMemoryReading.jsonValue(before.rssBytes),
            "daemon_rss_immediately_after_bytes": ProcessMemoryReading.jsonValue(
                immediatelyAfter.rssBytes
            ),
            "daemon_rss_after_bytes": ProcessMemoryReading.jsonValue(after.rssBytes),
            "daemon_rss_net_change_bytes": netChange(before.rssBytes, after.rssBytes),
            "daemon_physical_footprint_before_bytes": ProcessMemoryReading.jsonValue(
                before.physicalFootprintBytes
            ),
            "daemon_physical_footprint_immediately_after_bytes": ProcessMemoryReading.jsonValue(
                immediatelyAfter.physicalFootprintBytes
            ),
            "daemon_physical_footprint_after_bytes": ProcessMemoryReading.jsonValue(
                after.physicalFootprintBytes
            ),
            "daemon_physical_footprint_net_change_bytes": netChange(
                before.physicalFootprintBytes,
                after.physicalFootprintBytes
            ),
        ]) { _, new in new }
        return fields
    }

    private func netChange(_ before: Int?, _ after: Int?) -> JSONValue {
        guard let before, let after else { return .null }
        return .int(after - before)
    }
}

/// Samples RSS around a teardown so the before/after pair describes an actual
/// change. Stabilization samples are retained as readings; none are replaced
/// with a lower value. Child-process exit is not inferred from daemon RSS.
public enum SnuffMemory {
    public static let settleNanoseconds: UInt64 = 150_000_000
    public static let stabilityToleranceBytes = 256 * 1024
    public static let maximumStabilizationSamples = 4

    @MainActor
    public static func sample(
        read: () -> ProcessMemoryReading = { SystemMetrics.memoryReading() },
        teardown: () -> Void,
        settle: () async -> Void = {
            try? await Task.sleep(nanoseconds: SnuffMemory.settleNanoseconds)
        }
    ) async -> SnuffSample {
        let before = read()
        teardown()
        let immediatelyAfter = read()
        var readings = [before, immediatelyAfter]
        var previousRSS = immediatelyAfter.rssBytes ?? before.rssBytes
        var previousFootprint = immediatelyAfter.physicalFootprintBytes
            ?? before.physicalFootprintBytes
        var after = immediatelyAfter
        var rssIsStable = false
        var footprintIsStable = false
        for sampleIndex in 0..<maximumStabilizationSamples {
            if sampleIndex > 0 {
                let hasRSS = readings.contains { $0.rssBytes != nil }
                let hasFootprint = readings.contains { $0.physicalFootprintBytes != nil }
                if (!hasRSS || rssIsStable) && (!hasFootprint || footprintIsStable) {
                    break
                }
            }
            await settle()
            after = read()
            readings.append(after)
            if let currentRSS = after.rssBytes {
                rssIsStable = previousRSS.map {
                    abs(currentRSS - $0) <= stabilityToleranceBytes
                } ?? false
                previousRSS = currentRSS
            } else {
                rssIsStable = false
            }
            if let currentFootprint = after.physicalFootprintBytes {
                footprintIsStable = previousFootprint.map {
                    abs(currentFootprint - $0) <= stabilityToleranceBytes
                } ?? false
                previousFootprint = currentFootprint
            } else {
                footprintIsStable = false
            }
        }
        return SnuffSample(
            before: before,
            immediatelyAfter: immediatelyAfter,
            after: after,
            readings: readings,
            rssStability: after.rssBytes == nil
                ? .unavailable
                : (rssIsStable ? .stable : .unstable),
            physicalFootprintStability: after.physicalFootprintBytes == nil
                ? .unavailable
                : (footprintIsStable ? .stable : .unstable)
        )
    }
}

public struct SnuffOutcome: Equatable, Sendable {
    public var sessionIDs: [String]
    public var measurement: SnuffSample
    public var remaining: Int

    public var rssBefore: Int? { measurement.before.rssBytes }
    public var rssAfter: Int? { measurement.after.rssBytes }

    public var jsonObject: JSONObject {
        var fields = measurement.jsonFields
        fields["snuffed"] = .array(sessionIDs.map(JSONValue.string))
        fields["pages_surviving"] = .int(remaining)
        return fields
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
        let before = SystemMetrics.memoryReading()
        removeSession(id: id)
        let after = SystemMetrics.memoryReading()
        return SnuffOutcome(
            sessionIDs: [id],
            measurement: .immediate(before: before, after: after),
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
            measurement: sample,
            remaining: sessions.count
        )
    }

    public func snuffAll() -> SnuffOutcome {
        let before = SystemMetrics.memoryReading()
        let ids = order
        teardownAll()
        let after = SystemMetrics.memoryReading()
        return SnuffOutcome(
            sessionIDs: ids,
            measurement: .immediate(before: before, after: after),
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
            measurement: sample,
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
