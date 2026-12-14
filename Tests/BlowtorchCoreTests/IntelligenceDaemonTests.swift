import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

final class IntelligenceDaemonTests: DaemonTestCase {
    private let richHTML = """
    <html><head><title>Intelligence Fixture</title></head><body>
      <h1>Welcome</h1>
      <button id="ship">Ship it</button>
      <button id="signin1">Sign in</button>
      <button id="signin2">Sign in</button>
      <form name="login" action="/login" method="post">
        <label for="email">Email</label>
        <input id="email" name="email" type="email" required>
        <label for="pw">Password</label>
        <input id="pw" name="password" type="password" required>
        <button type="submit">Log in</button>
      </form>
      <p id="out">ready</p>
      <script>
        document.getElementById('ship').addEventListener('click', function () {
          document.getElementById('out').textContent = 'Done';
        });
        console.error('fixture console error');
      </script>
    </body></html>
    """

    private func igniteRich(_ daemon: Daemon) async throws -> String {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchRich-\(UUID().uuidString).html")
        try richHTML.write(to: fixture, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: fixture) }
        let response = await daemon.dispatch(Wire.request(
            "ignite",
            arguments: ["https://fixture.test/index.html"],
            options: mockOptions(fixture: fixture)
        ))
        XCTAssertEqual(response["ok"]?.boolValue, true, "ignite failed: \(response)")
        return try XCTUnwrap(response["session"]?.stringValue)
    }

    func testSemanticLocateResolvesAndReportsAmbiguity() async throws {
        let daemon = try makeDaemon()
        let session = try await igniteRich(daemon)

        let ambiguous = await daemon.dispatch(Wire.request(
            "locate",
            arguments: [session],
            options: ["role": .string("button"), "name": .string("Sign in")]
        ))
        XCTAssertEqual(ambiguous["ok"]?.boolValue, true)
        XCTAssertEqual(ambiguous["resolved"]?.boolValue, false)
        XCTAssertEqual(ambiguous["ambiguous"]?.boolValue, true)
        XCTAssertEqual(ambiguous["count"]?.intValue, 2)

        let exact = await daemon.dispatch(Wire.request(
            "locate",
            arguments: [session],
            options: ["role": .string("button"), "name": .string("Ship it")]
        ))
        XCTAssertEqual(exact["ok"]?.boolValue, true)
        XCTAssertEqual(exact["resolved"]?.boolValue, true)
        XCTAssertNotNil(exact["block"]?.stringValue)
    }

    func testSemanticActNeverClicksAnAmbiguousTarget() async throws {
        let daemon = try makeDaemon()
        let session = try await igniteRich(daemon)
        let response = await daemon.dispatch(Wire.request(
            "act",
            arguments: [session],
            options: [
                "role": .string("button"),
                "name": .string("Sign in"),
                "action": .string("click"),
            ]
        ))
        XCTAssertEqual(response["ok"]?.boolValue, false)
        XCTAssertEqual(Wire.error(from: response)?.code, .ambiguousTarget)
        XCTAssertEqual(response["count"]?.intValue, 2)
    }

    func testNthExplicitlyDisambiguatesAnAct() async throws {
        let daemon = try makeDaemon()
        let session = try await igniteRich(daemon)
        let response = await daemon.dispatch(Wire.request(
            "act",
            arguments: [session],
            options: [
                "role": .string("button"),
                "name": .string("Sign in"),
                "action": .string("click"),
                "nth": .int(0),
            ]
        ))
        XCTAssertEqual(response["ok"]?.boolValue, true, "\(response)")
        XCTAssertEqual(response["action"]?.stringValue, "click")
    }

    func testFormsAndSensitiveFillRedaction() async throws {
        let daemon = try makeDaemon()
        let session = try await igniteRich(daemon)

        let forms = await daemon.dispatch(Wire.request("forms", arguments: [session]))
        XCTAssertEqual(forms["ok"]?.boolValue, true)
        XCTAssertEqual(forms["form_count"]?.intValue, 1)
        let form = try XCTUnwrap(forms["forms"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(form["name"]?.stringValue, "login")
        let fields = try XCTUnwrap(form["fields"]?.arrayValue)
        XCTAssertEqual(fields.count, 2)
        let password = try XCTUnwrap(fields.first { $0["sensitive"]?.boolValue == true }?.objectValue)
        let passwordBlock = try XCTUnwrap(password["block"]?.stringValue)
        XCTAssertEqual(password["input_type"]?.stringValue, "password")
        XCTAssertNil(password["value"])

        let fill = await daemon.dispatch(Wire.request(
            "fill",
            arguments: [session, passwordBlock, "hunter2"]
        ))
        XCTAssertEqual(fill["ok"]?.boolValue, true)
        XCTAssertEqual(fill["sensitive"]?.boolValue, true)

        let after = await daemon.dispatch(Wire.request("forms", arguments: [session]))
        let encoded = try JSONEncoder().encode(JSONValue.object(after))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("hunter2"))

        daemon.ash.flush()
        let ash = try String(contentsOf: daemon.paths.ashLog, encoding: .utf8)
        XCTAssertFalse(ash.contains("hunter2"))
        XCTAssertTrue(ash.contains("text_redacted"))
    }

    func testActClickAndMonitorUntilText() async throws {
        let daemon = try makeDaemon()
        let session = try await igniteRich(daemon)

        let click = await daemon.dispatch(Wire.request(
            "act",
            arguments: [session],
            options: [
                "role": .string("button"),
                "name": .string("Ship it"),
                "action": .string("click"),
            ]
        ))
        XCTAssertEqual(click["ok"]?.boolValue, true, "\(click)")

        let monitor = await daemon.dispatch(Wire.request(
            "monitor",
            arguments: [session],
            options: [
                "until_text": .string("Done"),
                "timeout_ms": .int(2_000),
                "poll_ms": .int(100),
            ]
        ))
        XCTAssertEqual(monitor["ok"]?.boolValue, true, "\(monitor)")
        XCTAssertEqual(monitor["met"]?.boolValue, true)
        XCTAssertEqual(monitor["changed"]?.boolValue, true)
        XCTAssertEqual(monitor["reason"]?.stringValue, "text")
    }

    func testMonitorTimeoutIsBoundedAndReturnsDiagnostics() async throws {
        let daemon = try makeDaemon()
        let session = try await igniteRich(daemon)
        let monitor = await daemon.dispatch(Wire.request(
            "monitor",
            arguments: [session],
            options: [
                "until_text": .string("Never appears"),
                "timeout_ms": .int(250),
                "poll_ms": .int(100),
            ]
        ))
        XCTAssertEqual(monitor["ok"]?.boolValue, false)
        XCTAssertEqual(Wire.error(from: monitor)?.code, .timeout)
        XCTAssertEqual(monitor["reason"]?.stringValue, "timeout")
        XCTAssertEqual(monitor["met"]?.boolValue, false)
        XCTAssertNotNil(monitor["polls"]?.intValue)
    }

    func testHumanApprovalGateAndReplayPrevention() async throws {
        let daemon = try makeDaemon()
        let session = try await igniteRich(daemon)
        let request = Wire.request(
            "act",
            arguments: [session],
            options: [
                "role": .string("button"),
                "name": .string("Ship it"),
                "action": .string("click"),
                "require_approval": .bool(true),
                "approval_reason": .string("fixture test"),
            ]
        )
        let gated = await daemon.dispatch(request)
        XCTAssertEqual(gated["ok"]?.boolValue, false)
        XCTAssertEqual(Wire.error(from: gated)?.code, .approvalRequired)
        let approvalID = try XCTUnwrap(gated["approval_id"]?.stringValue)

        let approved = await daemon.dispatch(Wire.request(
            "approvals",
            arguments: ["approve", approvalID]
        ))
        XCTAssertEqual(approved["ok"]?.boolValue, true, "\(approved)")

        var retry = request
        var retryOptions = retry["options"]?.objectValue ?? [:]
        retryOptions["approval_id"] = .string(approvalID)
        retryOptions.removeValue(forKey: "require_approval")
        retry["options"] = .object(retryOptions)
        let acted = await daemon.dispatch(retry)
        XCTAssertEqual(acted["ok"]?.boolValue, true, "\(acted)")
        XCTAssertEqual(acted["approval_id"]?.stringValue, approvalID)

        let replay = await daemon.dispatch(retry)
        XCTAssertEqual(replay["ok"]?.boolValue, false)
        XCTAssertEqual(Wire.error(from: replay)?.code, .approvalInvalid)
    }

    func testApprovalKeywordPolicyUsesSemanticName() async throws {
        let daemon = try makeDaemon()
        let session = try await igniteRich(daemon)
        try daemon.configStore.set(.array([.string("Ship")]), for: "approval_keywords")
        let response = await daemon.dispatch(Wire.request(
            "act",
            arguments: [session],
            options: [
                "role": .string("button"),
                "name": .string("Ship it"),
                "action": .string("click"),
            ]
        ))
        XCTAssertEqual(Wire.error(from: response)?.code, .approvalRequired)
        XCTAssertNotNil(response["approval_id"]?.stringValue)
    }

    func testDiagnoseReportsDOMConsoleAndLimitations() async throws {
        let daemon = try makeDaemon()
        let session = try await igniteRich(daemon)
        let response = await daemon.dispatch(Wire.request("diagnose", arguments: [session]))
        XCTAssertEqual(response["ok"]?.boolValue, true, "\(response)")
        XCTAssertEqual(response["dom"]?["ready_state"]?.stringValue, "complete")
        XCTAssertEqual(response["dom"]?["instrumented"]?.boolValue, true)
        let errors = response["console"]?["errors"]?.arrayValue ?? []
        XCTAssertTrue(errors.contains { ($0["message"]?.stringValue ?? "").contains("fixture console error") })
        XCTAssertNotNil(response["limitations"]?.arrayValue)
        XCTAssertNotNil(response["navigation"]?["timing"])
    }

    func testMemoryLearnShowAndForget() async throws {
        let daemon = try makeDaemon()
        let session = try await igniteRich(daemon)
        try daemon.configStore.set(.bool(true), for: "memory_enabled")

        let learned = await daemon.dispatch(Wire.request("memory", arguments: ["learn", session]))
        XCTAssertEqual(learned["ok"]?.boolValue, true, "\(learned)")
        XCTAssertEqual(learned["host"]?.stringValue, "fixture.test")
        XCTAssertGreaterThan(learned["added"]?.intValue ?? 0, 0)

        let list = await daemon.dispatch(Wire.request("memory", arguments: ["list"]))
        XCTAssertEqual(list["ok"]?.boolValue, true)
        XCTAssertEqual(list["domain_count"]?.intValue, 1)

        let show = await daemon.dispatch(Wire.request(
            "memory",
            arguments: ["show", "fixture.test"]
        ))
        XCTAssertEqual(show["ok"]?.boolValue, true)
        let encoded = String(decoding: try JSONEncoder().encode(JSONValue.object(show)), as: UTF8.self)
        XCTAssertFalse(encoded.contains("\"value\""))
        XCTAssertTrue(encoded.contains("Ship it"))

        let forgot = await daemon.dispatch(Wire.request(
            "memory",
            arguments: ["forget", "fixture.test"]
        ))
        XCTAssertEqual(forgot["ok"]?.boolValue, true)
        XCTAssertEqual(forgot["removed"]?.boolValue, true)

        let missing = await daemon.dispatch(Wire.request(
            "memory",
            arguments: ["show", "fixture.test"]
        ))
        XCTAssertEqual(Wire.error(from: missing)?.code, .memoryNotFound)
    }

    func testMemoryWriteIsRefusedWhenDisabled() async throws {
        let daemon = try makeDaemon()
        let session = try await igniteRich(daemon)
        let response = await daemon.dispatch(Wire.request("memory", arguments: ["learn", session]))
        XCTAssertEqual(Wire.error(from: response)?.code, .policyRefused)
    }

    func testCollectDeduplicatesAndCleansUpSessions() async throws {
        let daemon = try makeDaemon()
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchCollect-\(UUID().uuidString).html")
        try richHTML.write(to: fixture, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: fixture) }

        var options = mockOptions(fixture: fixture)
        options["concurrency"] = .int(2)
        let response = await daemon.dispatch(Wire.request(
            "collect",
            arguments: ["https://fixture.test/a", "https://fixture.test/b"],
            options: options
        ))
        XCTAssertEqual(response["ok"]?.boolValue, true, "\(response)")
        XCTAssertEqual(response["page_count"]?.intValue, 2)
        XCTAssertEqual(response["result_count"]?.intValue, 1)
        XCTAssertEqual(response["duplicate_count"]?.intValue, 1)
        XCTAssertEqual(response["failure_count"]?.intValue, 0)
        let pages = try XCTUnwrap(response["pages"]?.arrayValue)
        XCTAssertEqual(pages.compactMap { $0["url"]?.stringValue }, ["https://fixture.test/a", "https://fixture.test/b"])
        XCTAssertEqual(pages[1]["duplicate_of"]?.stringValue, "https://fixture.test/a")
        XCTAssertEqual(daemon.sessions.count, 0)
    }

    func testReadExposesSemanticMetadata() async throws {
        let daemon = try makeDaemon()
        let session = try await igniteRich(daemon)
        let response = await daemon.dispatch(Wire.request("read", arguments: [session]))
        let blocks = try XCTUnwrap(response["blocks"]?.arrayValue)
        let password = blocks.first { $0["input_type"]?.stringValue == "password" }
        XCTAssertEqual(password?["sensitive"]?.boolValue, true)
        XCTAssertNotNil(password?["form"]?.stringValue)
        XCTAssertEqual(password?["value"]?.stringValue, "")
    }
}
