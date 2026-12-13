import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

/// BUG 4: a failed navigation used to serialize phases that never ran as `0`,
/// which reads as "instant" rather than "unknown".
final class TimingUnknownPhaseTests: XCTestCase {
    func testFailedNavigationMarksUnreachedPhasesAsNull() {
        let timing = NavigationTiming(ttfbMs: 31_880, settledMs: 31_880)
        let json = timing.jsonObject(unreachedAsNull: true)

        XCTAssertEqual(json["dns_ms"], .null)
        XCTAssertEqual(json["connect_ms"], .null)
        XCTAssertEqual(json["tls_ms"], .null)
        XCTAssertEqual(json["dom_ready_ms"], .null)
        XCTAssertEqual(json["text_ms"], .null)
        // Phases that did produce a reading stay numeric.
        XCTAssertEqual(json["ttfb_ms"], .int(31_880))
        XCTAssertEqual(json["settled_ms"], .int(31_880))
    }

    func testFlamePhasesAgreeWithTiming() {
        let navigation = NavigationTiming(ttfbMs: 50, settledMs: 90)
        let flame = FlameTiming(navigation: navigation, network: nil)
        let json = flame.jsonObject(unreachedAsNull: true)

        XCTAssertEqual(json["dns_ms"], .null)
        XCTAssertEqual(json["ttfb_ms"], .int(50))
        XCTAssertEqual(json["settled_ms"], .int(90))

        let phases = json["phases"]?.arrayValue ?? []
        let byName = Dictionary(uniqueKeysWithValues: phases.compactMap { entry -> (String, JSONValue)? in
            guard let name = entry["phase"]?.stringValue, let ms = entry["ms"] else { return nil }
            return (name, ms)
        })
        XCTAssertEqual(byName["dns"], .null)
        XCTAssertEqual(byName["dom_ready"], .null)
        XCTAssertEqual(byName["ttfb"], .int(50))
        XCTAssertEqual(byName["settled"], .int(90))
    }

    func testSuccessfulTimingStillReportsZeroPhases() {
        let timing = NavigationTiming()
        XCTAssertEqual(timing.jsonObject()["dns_ms"], .int(0))
    }
}
