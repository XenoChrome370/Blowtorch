import XCTest
@testable import BlowtorchProtocol

final class ScriptTests: XCTestCase {
    func testParsesDirectivesAndCommands() throws {
        let source = """
        # find the cheapest fare
        @nozzle travel
        @temper rss=96mb wall=20s
        ignite https://flights.example/search
        read --format outline
        click b41
        wait-for "Results"
        snuff
        """
        let statements = try Script.parse(source)
        XCTAssertEqual(statements.count, 7)

        guard case .directive(let name, let arguments) = statements[0].kind else {
            return XCTFail("expected a directive")
        }
        XCTAssertEqual(name, "nozzle")
        XCTAssertEqual(arguments, ["travel"])

        guard case .directive(let temper, let values) = statements[1].kind else {
            return XCTFail("expected a directive")
        }
        XCTAssertEqual(temper, "temper")
        XCTAssertEqual(values, ["rss=96mb", "wall=20s"])

        guard case .command(let tokens) = statements[4].kind else {
            return XCTFail("expected a command")
        }
        XCTAssertEqual(tokens, ["click", "b41"])
        XCTAssertEqual(statements[4].line, 6)
    }

    func testQuotingGroupsWhitespace() throws {
        let tokens = try Script.tokenize("wait-for \"Results for you\" now")
        XCTAssertEqual(tokens, ["wait-for", "Results for you", "now"])

        let single = try Script.tokenize("fill b1 'a \"quoted\" word'")
        XCTAssertEqual(single, ["fill", "b1", "a \"quoted\" word"])
    }

    func testCommentsOnlyStartAtTokenBoundary() throws {
        XCTAssertEqual(try Script.tokenize("click b1 # trailing"), ["click", "b1"])
        XCTAssertEqual(try Script.tokenize("spark b1 a#b"), ["spark", "b1", "a#b"])
    }

    func testUnterminatedQuoteFailsWithLine() {
        XCTAssertThrowsError(try Script.parse("click \"b1\n")) { error in
            XCTAssertEqual(error as? ScriptParseError, .malformed(line: 1, message: "unterminated quote"))
        }
    }

    func testBlankLinesAndDirectiveWithoutName() throws {
        XCTAssertEqual(try Script.parse("\n\n   \n").count, 0)
        XCTAssertThrowsError(try Script.parse("@")) { error in
            XCTAssertEqual(error as? ScriptParseError, .malformed(line: 1, message: "directive needs a name"))
        }
    }
}
