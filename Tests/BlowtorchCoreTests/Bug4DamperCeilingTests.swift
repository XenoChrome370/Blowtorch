import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

/// BUG 4: memory_floor_bytes reported the temper RSS ceiling even though
/// nothing enforced a floor.
final class Bug4DamperCeilingTests: DaemonTestCase {
    func testDamperReportsRssCeilingInsteadOfAFakeMemoryFloor() throws {
        let daemon = try makeDaemon()
        let response = daemon.damper(WireRequest(verb: "damper"), idleSince: Date())

        XCTAssertNil(response["memory_floor_bytes"])
        XCTAssertEqual(
            response["rss_ceiling_bytes"]?.intValue,
            daemon.configStore.config.rssCeilingBytes
        )
    }
}
