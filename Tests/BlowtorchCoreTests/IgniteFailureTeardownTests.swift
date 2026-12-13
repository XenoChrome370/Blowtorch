import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

/// A failed `ignite` used to leave the page it created in the session table,
/// where `bt ps` reported an unowned session until the idle damper fired.
final class IgniteFailureTeardownTests: DaemonTestCase {
    func testFailedIgniteDoesNotLeakASession() async throws {
        let daemon = try makeDaemon()

        // `.invalid` never resolves, so this ends in a timeout or a transport
        // failure within the short deadline; either way it must not survive.
        let request = Wire.request(
            "ignite",
            arguments: ["https://ignite-failure.invalid/"],
            options: [
                "ignore_robots": .bool(true),
                "timeout_ms": .int(250),
            ]
        )
        let response = await daemon.dispatch(request)

        XCTAssertEqual(response["ok"]?.boolValue, false, "\(response)")
        XCTAssertNotNil(response["error"]?.objectValue, "\(response)")

        let ps = await daemon.dispatch(Wire.request("ps"))
        XCTAssertEqual(ps["count"]?.intValue, 0, "\(ps)")
        XCTAssertEqual(ps["sessions"]?.arrayValue?.count, 0, "\(ps)")

        // The error response must not advertise a session id that no longer
        // exists either.
        let leaked = response["session"]?.stringValue ?? ""
        XCTAssertFalse(daemon.sessions.sessionIDs().contains(leaked), "\(ps)")
    }
}
