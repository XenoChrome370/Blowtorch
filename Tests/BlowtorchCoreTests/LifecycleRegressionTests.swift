import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

/// Regressions for remaining lifecycle defects found in the stabilization pass.
final class LifecycleRegressionTests: DaemonTestCase {
    func testGrepReadKeepsTheFullEmberEntry() async throws {
        let daemon = try makeDaemon()
        let ignite = try await igniteFixture(daemon)
        let id = try XCTUnwrap(ignite["session"]?.stringValue)
        let url = "https://fixture.test/index.html"

        let response = await daemon.dispatch(Wire.request(
            "read",
            arguments: [id],
            options: ["grep": .string("Body text")]
        ))

        XCTAssertEqual(response["ok"]?.boolValue, true, "read failed: \(response)")
        XCTAssertEqual(response["total_blocks"]?.intValue, 1)
        let entry = try XCTUnwrap(daemon.ember.entry(forURL: url))
        XCTAssertEqual(entry.blocks.count, 6, "grep replaced the cached page with its filtered window")
    }

    func testFailedURLReadTearsItsSessionDown() async throws {
        let daemon = try makeDaemon()
        let response = await daemon.dispatch(Wire.request(
            "read",
            arguments: ["http://127.0.0.1:1/unreachable"],
            options: ["ignore_robots": .bool(true)]
        ))

        XCTAssertEqual(response["ok"]?.boolValue, false)
        XCTAssertEqual(
            response["error"]?["code"]?.stringValue,
            ErrorCode.pageFailure.rawValue
        )
        XCTAssertEqual(daemon.sessions.count, 0, "a failed URL read left a dead session behind")
    }
}

@MainActor
final class SessionGateTests: XCTestCase {
    func testConcurrentAcquiresRunOneAtATime() async {
        let gate = SessionGate()
        var active = 0
        var maxActive = 0
        var completed = 0

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { @MainActor in
                    await gate.acquire()
                    active += 1
                    maxActive = max(maxActive, active)
                    try? await Task.sleep(nanoseconds: 5_000_000)
                    active -= 1
                    completed += 1
                    gate.release()
                }
            }
        }

        XCTAssertEqual(maxActive, 1)
        XCTAssertEqual(completed, 8)
        XCTAssertTrue(gate.isIdle)
    }
}
