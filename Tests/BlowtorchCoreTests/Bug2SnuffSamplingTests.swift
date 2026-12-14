import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

/// BUG 2: rss_before and rss_after were both read at the same instant, so the
/// snuff memory claim was meaningless.
final class Bug2SnuffSamplingTests: DaemonTestCase {
    func testSnuffPreservesIncreasingRSSAfterTeardown() async {
        var events: [String] = []
        var reads = 0
        let sample = await SnuffMemory.sample(
            read: {
                reads += 1
                events.append("read\(reads)")
                let values = [1_000_000, 1_200_000, 1_600_000, 1_600_100]
                return ProcessMemoryReading(
                    rssBytes: values[reads - 1],
                    physicalFootprintBytes: values[reads - 1] + 100
                )
            },
            teardown: { events.append("teardown") },
            settle: { events.append("settle") }
        )

        XCTAssertEqual(sample.before.rssBytes, 1_000_000)
        XCTAssertEqual(sample.immediatelyAfter.rssBytes, 1_200_000)
        XCTAssertEqual(sample.after.rssBytes, 1_600_100)
        XCTAssertEqual(sample.rssStability, .stable)
        XCTAssertEqual(sample.physicalFootprintStability, .stable)
        XCTAssertEqual(sample.jsonFields["rss_net_change_bytes"], .int(600_100))
        XCTAssertEqual(sample.jsonFields["rss_still_resident_bytes"], .int(1_600_100))
        XCTAssertEqual(sample.jsonFields["rss_reclamation_attributable_to_session"], .bool(false))
        XCTAssertEqual(sample.jsonFields["physical_footprint_stability"], .string("stable"))
        XCTAssertEqual(
            sample.jsonFields["physical_footprint_samples_bytes"],
            .array([1_000_100, 1_200_100, 1_600_100, 1_600_200].map(JSONValue.int))
        )
        XCTAssertNil(sample.jsonFields["rss_reclaimed_bytes"])
        XCTAssertEqual(events, ["read1", "teardown", "read2", "settle", "read3", "settle", "read4"])
    }

    func testPhysicalFootprintContinuesSamplingAfterRSSStabilizes() async {
        var readings = [
            ProcessMemoryReading(rssBytes: 1_000_000, physicalFootprintBytes: 1_000_000),
            ProcessMemoryReading(rssBytes: 2_000_000, physicalFootprintBytes: 2_000_000),
            ProcessMemoryReading(rssBytes: 2_000_000, physicalFootprintBytes: 3_000_000),
            ProcessMemoryReading(rssBytes: 2_000_000, physicalFootprintBytes: 4_000_000),
            ProcessMemoryReading(rssBytes: 2_000_000, physicalFootprintBytes: 4_100_000),
        ]
        let sample = await SnuffMemory.sample(
            read: { readings.removeFirst() },
            teardown: {},
            settle: {}
        )

        XCTAssertEqual(sample.readings.count, 5)
        XCTAssertEqual(sample.after.physicalFootprintBytes, 4_100_000)
        XCTAssertEqual(sample.rssStability, .stable)
        XCTAssertEqual(sample.physicalFootprintStability, .stable)
    }

    func testSnuffReportsDecreasingRSSWithoutSessionAttribution() async {
        var readings = [1_000, 800, 790]
        let sample = await SnuffMemory.sample(
            read: {
                ProcessMemoryReading(
                    rssBytes: readings.removeFirst(),
                    physicalFootprintBytes: nil
                )
            },
            teardown: {},
            settle: {}
        )

        XCTAssertEqual(sample.after.rssBytes, 790)
        XCTAssertEqual(sample.jsonFields["rss_net_change_bytes"], .int(-210))
        XCTAssertEqual(
            sample.jsonFields["rss_reclamation_attributable_to_session"],
            .bool(false)
        )
        XCTAssertEqual(sample.jsonFields["physical_footprint_after_bytes"], .null)
        XCTAssertEqual(sample.rssStability, .stable)
        XCTAssertEqual(sample.physicalFootprintStability, .unavailable)
    }

    func testSnuffReportsUnavailableRSSInsteadOfZero() async {
        let sample = await SnuffMemory.sample(
            read: { ProcessMemoryReading(rssBytes: nil, physicalFootprintBytes: nil) },
            teardown: {},
            settle: {}
        )

        XCTAssertEqual(sample.before.rssBytes, nil)
        XCTAssertEqual(sample.after.rssBytes, nil)
        XCTAssertEqual(sample.jsonFields["rss_before"], .null)
        XCTAssertEqual(sample.jsonFields["rss_after"], .null)
        XCTAssertEqual(sample.jsonFields["rss_net_change_bytes"], .null)
        XCTAssertEqual(sample.rssStability, .unavailable)
        XCTAssertEqual(sample.physicalFootprintStability, .unavailable)
    }

    func testSnuffTreatsZeroAndNegativeRSSAsInvalid() async {
        var readings = [0, -1, 0, -2, 0, -3]
        let sample = await SnuffMemory.sample(
            read: {
                ProcessMemoryReading(
                    rssBytes: readings.removeFirst(),
                    physicalFootprintBytes: 0
                )
            },
            teardown: {},
            settle: {}
        )

        XCTAssertTrue(sample.readings.allSatisfy { $0.rssBytes == nil })
        XCTAssertTrue(sample.readings.allSatisfy { $0.physicalFootprintBytes == nil })
        XCTAssertEqual(sample.rssStability, .unavailable)
        XCTAssertEqual(sample.physicalFootprintStability, .unavailable)
    }
}
