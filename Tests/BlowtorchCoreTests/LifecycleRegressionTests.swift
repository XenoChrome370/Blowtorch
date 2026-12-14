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
            arguments: ["https://unreachable.invalid/unreachable"],
            options: ["ignore_robots": .bool(true)]
        ))

        XCTAssertEqual(response["ok"]?.boolValue, false)
        XCTAssertEqual(
            response["error"]?["code"]?.stringValue,
            ErrorCode.pageFailure.rawValue
        )
        XCTAssertEqual(daemon.sessions.count, 0, "a failed URL read left a dead session behind")
    }

    func testRepeatedMockedSessionTeardownLeavesNoSessionReferences() async throws {
        let daemon = try makeDaemon()
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchLifecycle-\(UUID().uuidString).html")
        try fixtureHTML.write(to: fixture, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: fixture) }

        for _ in 0..<3 {
            let ignite = await daemon.dispatch(Wire.request(
                "ignite",
                arguments: ["https://fixture.test/repeated"],
                options: mockOptions(fixture: fixture)
            ))
            XCTAssertEqual(ignite["ok"]?.boolValue, true, "ignite failed: \(ignite)")
            let id = try XCTUnwrap(ignite["session"]?.stringValue)
            let session = try XCTUnwrap(daemon.sessions.session(id: id))
            XCTAssertEqual(session.summary["rss_bytes"], .null)
            XCTAssertEqual(session.summary["physical_footprint_bytes"], .null)

            let snuff = await daemon.dispatch(Wire.request("snuff", arguments: [id]))

            XCTAssertEqual(snuff["ok"]?.boolValue, true, "snuff failed: \(snuff)")
            XCTAssertEqual(snuff["pages_surviving"]?.intValue, 0)
            XCTAssertEqual(daemon.sessions.count, 0)
        }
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
