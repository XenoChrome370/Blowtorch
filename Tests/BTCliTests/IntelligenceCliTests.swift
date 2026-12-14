import BlowtorchProtocol
import XCTest
@testable import bt

final class IntelligenceCliTests: XCTestCase {
    func testSemanticAndMonitorFlagsParse() throws {
        let act = try ArgumentParser.parse([
            "act", "4f2a", "--role", "button", "--name", "Sign in", "--action", "click",
            "--fuzzy", "--nth", "1", "--memory", "--learn", "--require-approval",
        ])
        XCTAssertEqual(act.value("--role"), "button")
        XCTAssertEqual(act.value("--name"), "Sign in")
        XCTAssertEqual(act.value("--action"), "click")
        XCTAssertTrue(act.flag("--fuzzy"))
        XCTAssertTrue(act.flag("--memory"))
        XCTAssertTrue(act.flag("--learn"))
        XCTAssertTrue(act.flag("--require-approval"))

        let watch = try ArgumentParser.parse([
            "watch", "4f2a", "--until-text", "Done", "--poll", "250ms",
        ])
        XCTAssertTrue(CLI.hasMonitorCondition(watch))
        XCTAssertEqual(watch.value("--until-text"), "Done")
    }

    func testMakeRequestMapsSemanticAct() throws {
        let invocation = try ArgumentParser.parse([
            "act", "4f2a", "--role", "button", "--name", "Sign in",
            "--action", "fill", "--value", "jane@example.com", "--file", "a.txt",
        ])
        let request = try CLI.makeRequest(invocation, verb: "act", stdoutIsTTY: false)
        XCTAssertEqual(request.verb, "act")
        XCTAssertEqual(request.arguments, ["4f2a"])
        XCTAssertEqual(request.options["role"], .string("button"))
        XCTAssertEqual(request.options["name"], .string("Sign in"))
        XCTAssertEqual(request.options["action"], .string("fill"))
        XCTAssertEqual(request.options["value"], .string("jane@example.com"))
        XCTAssertEqual(request.options["files"], .array([.string("a.txt")]))
    }

    func testMakeRequestMapsMonitorConditions() throws {
        let invocation = try ArgumentParser.parse([
            "monitor", "4f2a", "--until-changed", "b12", "--poll", "100ms", "--timeout", "5s",
        ])
        let request = try CLI.makeRequest(invocation, verb: "monitor", stdoutIsTTY: false)
        XCTAssertEqual(request.verb, "monitor")
        XCTAssertEqual(request.options["until_changed"], .string("b12"))
        XCTAssertEqual(request.options["poll_ms"], .int(100))
        XCTAssertEqual(request.options["timeout_ms"], .int(5_000))
    }

    func testMakeRequestReadsCollectURLFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CollectCliTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("urls.txt")
        try """
        # comment
        https://a.example
        https://b.example
        """.write(to: file, atomically: true, encoding: .utf8)

        let invocation = try ArgumentParser.parse([
            "collect", "--from", file.path, "--concurrency", "2", "--keep",
        ])
        let request = try CLI.makeRequest(invocation, verb: "collect", stdoutIsTTY: false)
        XCTAssertEqual(request.arguments, ["https://a.example", "https://b.example"])
        XCTAssertEqual(request.options["concurrency"], .int(2))
        XCTAssertEqual(request.options["keep"], .bool(true))
    }

    func testApprovalAndMemoryRequests() throws {
        let approvals = try ArgumentParser.parse(["approvals", "approve", "5f3c9a2e7b1d4c60", "--note", "ok"])
        let request = try CLI.makeRequest(approvals, verb: "approvals", stdoutIsTTY: false)
        XCTAssertEqual(request.arguments, ["approve", "5f3c9a2e7b1d4c60"])
        XCTAssertEqual(request.options["note"], .string("ok"))
        XCTAssertEqual(request.options["all"], .bool(false))

        let memory = try ArgumentParser.parse(["memory", "forget", "example.com", "--key", "abc", "--dry"])
        let memoryRequest = try CLI.makeRequest(memory, verb: "memory", stdoutIsTTY: false)
        XCTAssertEqual(memoryRequest.arguments, ["forget", "example.com"])
        XCTAssertEqual(memoryRequest.options["key"], .string("abc"))
        XCTAssertEqual(memoryRequest.options["dry"], .bool(true))
    }

    func testNewVerbsHaveHelpAndCompletions() {
        for verb in ["locate", "act", "forms", "monitor", "collect", "diagnose", "approvals", "memory"] {
            let text = Help.text(for: verb)
            XCTAssertTrue(text.contains("bt \(verb)"), verb)
            XCTAssertTrue(text.contains("exit codes:"), verb)
            for shell in ["bash", "zsh", "fish"] {
                XCTAssertTrue(Completions.script(for: shell)?.contains(verb) == true, "\(shell) \(verb)")
            }
        }
    }
}
