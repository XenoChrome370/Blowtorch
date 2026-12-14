import XCTest
@testable import BlowtorchProtocol

final class IntelligenceProtocolTests: XCTestCase {
    func testNewErrorCodesMapToExistingExitCodes() {
        XCTAssertEqual(ErrorCode.ambiguousTarget.exitCode, .usage)
        XCTAssertEqual(ErrorCode.assertionFailed.exitCode, .pageFailure)
        XCTAssertEqual(ErrorCode.approvalRequired.exitCode, .policyRefused)
        XCTAssertEqual(ErrorCode.approvalInvalid.exitCode, .policyRefused)
        XCTAssertEqual(ErrorCode.memoryNotFound.exitCode, .notFound)
    }

    func testNewPathsAndConfigKeys() throws {
        let paths = BlowtorchPaths(root: URL(fileURLWithPath: "/tmp/torch"))
        XCTAssertEqual(paths.approvalsDirectory.path, "/tmp/torch/approvals")
        XCTAssertEqual(paths.memoryDirectory.path, "/tmp/torch/memory")

        var config = TorchConfig()
        XCTAssertFalse(config.memoryEnabled)
        try config.set(.bool(true), for: "memory_enabled")
        try config.set(.int(12), for: "memory_max_entries")
        try config.set(.string("click, upload"), for: "approval_actions")
        XCTAssertTrue(config.memoryEnabled)
        XCTAssertEqual(config.memoryMaxEntries, 12)
        XCTAssertEqual(config.approvalActions, ["click", "upload"])
        XCTAssertEqual(try config.value(for: "memory_enabled"), .bool(true))
    }

    func testSubstitutionLeavesUnknownVariablesAlone() {
        let variables = ["session": "4f2a", "target": "Sign in"]
        XCTAssertEqual(
            Script.substitute(["$session", "--name", "${target}", "$missing"], variables: variables),
            ["4f2a", "--name", "Sign in", "$missing"]
        )
    }

    func testCaptureReadsTopLevelFields() {
        let response: JSONObject = [
            "session": "4f2a",
            "status": 200,
            "ok": true,
            "blocks": [["id": "b1"]],
        ]
        XCTAssertEqual(Script.capture(response, field: "session"), "4f2a")
        XCTAssertEqual(Script.capture(response, field: "status"), "200")
        XCTAssertEqual(Script.capture(response, field: "ok"), "true")
        XCTAssertNotNil(Script.capture(response, field: "blocks"))
        XCTAssertNil(Script.capture(response, field: "missing"))
    }

    func testConditionsUseLastResponseAndVariables() {
        let context = ScriptContext(
            variables: ["session": "4f2a", "state": "ready"],
            lastResponse: [
                "ok": true,
                "url": "https://example.com/done",
                "title": "Done",
                "status": 200,
                "text": "Order confirmed",
            ],
            lastOK: true
        )
        XCTAssertTrue(ScriptCondition.evaluate(["ok"], context: context))
        XCTAssertTrue(ScriptCondition.evaluate(["text", "confirmed"], context: context))
        XCTAssertFalse(ScriptCondition.evaluate(["text", "missing"], context: context))
        XCTAssertTrue(ScriptCondition.evaluate(["url", "contains", "/done"], context: context))
        XCTAssertTrue(ScriptCondition.evaluate(["status", "200"], context: context))
        XCTAssertTrue(ScriptCondition.evaluate(["var", "state", "equals", "ready"], context: context))
        XCTAssertFalse(ScriptCondition.evaluate(["var", "state", "equals", "busy"], context: context))
    }

    func testAssertionsFailWithActionableMessages() {
        let response: JSONObject = [
            "ok": true,
            "url": "https://example.com",
            "title": "Example",
            "status": 200,
            "text": "Welcome\nSecond line",
        ]
        XCTAssertNil(ScriptAssertion.check(["text", "welcome"], response: response))
        XCTAssertNil(ScriptAssertion.check(["url", "example.com"], response: response))
        XCTAssertNotNil(ScriptAssertion.check(["text", "missing"], response: response))
        XCTAssertNotNil(ScriptAssertion.check(["status", "404"], response: response))
        XCTAssertNotNil(ScriptAssertion.check(["unknown"], response: response))
        let failure = ScriptAssertion.check(["text", "missing"], response: response)
        XCTAssertTrue(failure?.message.contains("missing") == true)
    }

    func testResponseTextUsesBlocksWhenTextIsAbsent() {
        let response: JSONObject = [
            "blocks": [
                ["text": "First", "name": ""],
                ["text": "", "name": "Second"],
            ],
        ]
        XCTAssertEqual(Script.responseText(response), "First\nSecond")
    }

    func testAshReplayReconstructsSemanticActions() {
        let events: [JSONObject] = [
            ["event": "navigate", "verb": "ignite", "session": "s1", "url": "https://example.com"],
            ["event": "action", "verb": "act", "session": "s1", "action": "click",
             "block": "b12", "locator": ["role": "button", "name": "Sign in", "fuzzy": false]],
            ["event": "action", "verb": "act", "session": "s1", "action": "fill",
             "block": "b4", "locator": ["role": "textbox", "name": "Email"], "value": "me@example.com"],
        ]
        let plan = AshReader.replayPlan(events: events, session: "s1")
        XCTAssertEqual(plan.map(\.verb), ["ignite", "act", "act"])
        XCTAssertEqual(plan[1].options["role"], .string("button"))
        XCTAssertEqual(plan[1].options["name"], .string("Sign in"))
        XCTAssertEqual(plan[1].options["action"], .string("click"))
        XCTAssertEqual(plan[2].options["value"], .string("me@example.com"))
    }
}
