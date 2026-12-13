import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

/// BUG 1: ignite hardcoded total_blocks 0, truncated false, and source
/// "network" even for a --mock document.
final class Bug1IgniteMetadataTests: DaemonTestCase {
    func testIgniteReportsRealBeamMetadataAndMockSource() async throws {
        let daemon = try makeDaemon()
        let response = try await igniteFixture(daemon)

        XCTAssertEqual(response["source"]?.stringValue, "mock")
        XCTAssertEqual(response["total_blocks"]?.intValue, 6)
        XCTAssertEqual(response["truncated"]?.boolValue, false)
    }
}
