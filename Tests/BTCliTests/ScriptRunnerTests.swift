import BlowtorchProtocol
import XCTest
@testable import bt

final class ScriptRunnerTests: XCTestCase {
    private func run(
        _ source: String,
        dry: Bool = false,
        send: @escaping ScriptRunner.Sender
    ) throws -> (code: Int32, lines: [JSONObject], errors: [String]) {
        let statements = try Script.parse(source)
        var lines: [JSONObject] = []
        var errors: [String] = []
        let code = ScriptRunner.execute(
            statements: statements,
            dry: dry,
            send: send,
            emit: { lines.append($0) },
            writeError: { errors.append($0) }
        )
        return (code, lines, errors)
    }

    func testVariablesCaptureAssertionsAndConditionals() throws {
        var sends: [String] = []
        let result = try run(
            """
            @set wanted Welcome
            ignite https://example.com
            @capture s session
            read --format text
            assert text "$wanted"
            @if var s == 4f2a
              click b12
            @else
              click b99
            @end
            """
        ) { request in
            sends.append(request.verb)
            if request.verb == "ignite" {
                return Wire.success(["session": "4f2a", "url": "https://example.com"])
            }
            if request.verb == "read" {
                return Wire.success(["session": "4f2a", "text": "Welcome to the page"])
            }
            return Wire.success(["session": "4f2a", "result": "ok"])
        }

        XCTAssertEqual(result.code, 0)
        XCTAssertEqual(sends, ["ignite", "read", "click"])
        XCTAssertTrue(result.lines.contains { $0["verb"]?.stringValue == "assert" && $0["ok"]?.boolValue == true })
        XCTAssertTrue(result.lines.contains { $0["verb"]?.stringValue == "click" })
        XCTAssertFalse(result.lines.contains { $0["verb"]?.stringValue == "click" && $0["ok"]?.boolValue == false })
    }

    func testAssertionFailureStopsWithLineNumber() throws {
        let result = try run(
            """
            ignite https://example.com
            read --format text
            assert text "Not there"
            click b12
            """
        ) { request in
            if request.verb == "ignite" { return Wire.success(["session": "4f2a"]) }
            return Wire.success(["session": "4f2a", "text": "Welcome"])
        }
        XCTAssertEqual(result.code, ExitCode.pageFailure.rawValue)
        let failed = try XCTUnwrap(result.lines.last)
        XCTAssertEqual(failed["verb"]?.stringValue, "assert")
        XCTAssertEqual(failed["line"]?.intValue, 3)
        XCTAssertEqual(Wire.error(from: failed)?.code, .assertionFailed)
    }

    func testRetryIsBoundedAndReportsAttempts() throws {
        var attempts = 0
        let result = try run(
            """
            ignite https://example.com
            @retry 3 delay=1ms
            click b13
            """
        ) { request in
            if request.verb == "ignite" { return Wire.success(["session": "4f2a"]) }
            attempts += 1
            if attempts < 3 {
                return Wire.failure(.pageFailure, message: "not yet")
            }
            return Wire.success(["session": "4f2a", "result": "ok"])
        }
        XCTAssertEqual(result.code, 0)
        XCTAssertEqual(attempts, 3)
        let click = try XCTUnwrap(result.lines.last)
        XCTAssertEqual(click["attempts"]?.intValue, 3)
        XCTAssertEqual(click["ok"]?.boolValue, true)
    }

    func testOnFailureContinueAllowsAIfFailedBranch() throws {
        let result = try run(
            """
            @on-failure continue
            ignite https://example.com
            click b404
            @if failed
              click b12
            @end
            """
        ) { request in
            if request.verb == "ignite" { return Wire.success(["session": "4f2a"]) }
            if request.arguments.last == "b404" {
                return Wire.failure(.blockNotFound, message: "no block b404")
            }
            return Wire.success(["session": "4f2a", "result": "ok"])
        }
        XCTAssertEqual(result.code, 0)
        XCTAssertEqual(result.lines.filter { $0["verb"]?.stringValue == "click" }.count, 2)
        XCTAssertEqual(result.lines.last?["ok"]?.boolValue, true)
    }

    func testIncludeExpansionPreservesSourceAndDetectsCycles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScriptRunnerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let fragment = root.appendingPathComponent("fragment.btl")
        let main = root.appendingPathComponent("main.btl")
        try "read --format text\n".write(to: fragment, atomically: true, encoding: .utf8)
        try "ignite https://example.com\n@include fragment.btl\n".write(to: main, atomically: true, encoding: .utf8)

        let statements = try ScriptRunner.expand(path: main.path)
        XCTAssertEqual(statements.count, 2)
        XCTAssertEqual(statements[1].source, fragment.path)

        try "@include main.btl\n".write(to: fragment, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ScriptRunner.expand(path: main.path))
    }

    func testDryRunPlansWithoutSending() throws {
        var sent = 0
        let result = try run(
            """
            ignite https://example.com
            read --format outline
            """,
            dry: true
        ) { _ in
            sent += 1
            return Wire.success([:])
        }
        XCTAssertEqual(result.code, 0)
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(result.lines.count, 2)
        XCTAssertTrue(result.lines.allSatisfy { $0["dry"]?.boolValue == true })
    }

    func testFillLineTextIsRedacted() throws {
        let result = try run(
            """
            ignite https://example.com
            fill b4 hunter2
            """
        ) { request in
            if request.verb == "ignite" { return Wire.success(["session": "4f2a"]) }
            return Wire.success(["session": "4f2a", "result": "ok"])
        }
        XCTAssertEqual(result.code, 0)
        let fill = try XCTUnwrap(result.lines.last)
        XCTAssertEqual(fill["verb"]?.stringValue, "fill")
        XCTAssertEqual(fill["line_text_redacted"]?.boolValue, true)
        XCTAssertNil(fill["line_text"])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(JSONValue.object(fill)), as: UTF8.self).contains("hunter2"))
    }
}
