import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

/// BUG 3: ember_retained was a constant true. The damper never discards ember,
/// so the field was removed rather than lied about.
final class Bug3DamperEmberTests: DaemonTestCase {
    func testDamperDoesNotReportConstantEmberRetention() throws {
        let daemon = try makeDaemon()
        let response = daemon.damper(WireRequest(verb: "damper"), idleSince: Date())

        XCTAssertEqual(response["ok"]?.boolValue, true)
        XCTAssertNil(response["ember_retained"])
    }
}
