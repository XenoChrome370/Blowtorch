import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

/// Shared fixture plumbing for daemon regressions.
@MainActor
class DaemonTestCase: XCTestCase {
    let fixtureHTML = """
    <html><head><title>Fixture Page</title></head><body>
      <h1>Smoke test</h1><p>Body text.</p>
      <button id="go">Ship it</button>
      <input type="text" name="q" placeholder="query">
      <a href="https://fixture.test/next.html">Next page</a>
      <p id="out">ready</p></body></html>
    """

    func makeDaemon() throws -> Daemon {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchBugTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = BlowtorchPaths(root: root)
        try paths.createDirectories()
        return Daemon(paths: paths)
    }

    func mockOptions(fixture: URL) -> JSONObject {
        [
            "ignore_robots": .bool(true),
            "mocks": .array([
                .object([
                    "pattern": .string("https://fixture.test/*"),
                    "path": .string(fixture.path),
                ]),
            ]),
        ]
    }

    func igniteFixture(_ daemon: Daemon) async throws -> JSONObject {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchFixture-\(UUID().uuidString).html")
        try fixtureHTML.write(to: fixture, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: fixture) }

        let request = Wire.request(
            "ignite",
            arguments: ["https://fixture.test/index.html"],
            options: mockOptions(fixture: fixture)
        )
        let response = await daemon.dispatch(request)
        XCTAssertEqual(response["ok"]?.boolValue, true, "ignite failed: \(response)")
        return response
    }
}
