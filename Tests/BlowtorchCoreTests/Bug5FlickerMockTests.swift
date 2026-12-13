import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

/// BUG 5: flicker probed and reloaded a mocked document over the network even
/// though the page never came from the network.
final class Bug5FlickerMockTests: DaemonTestCase {
    func testFlickerSucceedsOnAMockedSession() async throws {
        let daemon = try makeDaemon()
        let ignite = try await igniteFixture(daemon)
        let id = try XCTUnwrap(ignite["session"]?.stringValue)

        let response = await daemon.dispatch(Wire.request("flicker", arguments: [id]))

        XCTAssertEqual(response["ok"]?.boolValue, true, "flicker failed: \(response)")
        XCTAssertNotNil(response["diff"]?.arrayValue)
        XCTAssertEqual(response["extracted"]?.boolValue, true)
        XCTAssertEqual(response["url"]?.stringValue, "https://fixture.test/index.html")
    }
}
