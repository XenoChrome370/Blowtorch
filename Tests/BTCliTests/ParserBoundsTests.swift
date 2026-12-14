import XCTest
@testable import bt

/// Regressions for values that used to trap while converting an absurd but
/// syntactically valid CLI number into Int/UInt64.
final class ParserBoundsTests: XCTestCase {
    func testHugeDurationsAreBounded() {
        XCTAssertEqual(ArgumentParser.parseDuration("1e300"), 86_400)
        XCTAssertEqual(ArgumentParser.parseDuration("250ms"), 0.25)
        XCTAssertEqual(ArgumentParser.parseDuration("1.5s"), 1.5)
        XCTAssertEqual(ArgumentParser.parseDuration("2m"), 120)
        XCTAssertNil(ArgumentParser.parseDuration("nan"))
    }

    func testHugeByteSizesAreRejectedInsteadOfTrapping() {
        XCTAssertNil(ArgumentParser.parseByteSize("1e300"))
        XCTAssertNil(ArgumentParser.parseByteSize("1e300mb"))
        XCTAssertEqual(ArgumentParser.parseByteSize("64mb"), 64 * 1024 * 1024)
        XCTAssertEqual(ArgumentParser.parseByteSize("1024"), 1024)
    }

    func testHugePercentIsBounded() {
        XCTAssertEqual(ArgumentParser.parsePercent("1e300"), 100_000)
        XCTAssertNil(ArgumentParser.parsePercent("nan"))
    }
}
