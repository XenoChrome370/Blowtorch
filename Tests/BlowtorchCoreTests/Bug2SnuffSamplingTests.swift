import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

/// BUG 2: rss_before and rss_after were both read at the same instant, so the
/// snuff memory claim was meaningless.
final class Bug2SnuffSamplingTests: DaemonTestCase {
    func testSnuffSamplesRssOnBothSidesOfTeardownAndSettle() async {
        var events: [String] = []
        var reads = 0
        let sample = await SnuffMemory.sample(
            read: {
                reads += 1
                events.append("read\(reads)")
                return reads == 1 ? 1_000 : 400
            },
            teardown: { events.append("teardown") },
            settle: { events.append("settle") }
        )

        XCTAssertEqual(sample, SnuffSample(before: 1_000, after: 400))
        XCTAssertEqual(events, ["read1", "teardown", "settle", "read2"])
    }
}
