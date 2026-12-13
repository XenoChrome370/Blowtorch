import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

/// BUG 2: a daemon launched through a PATH symlink measured the link (71 bytes)
/// instead of the real binary, so `calibrate` passed a vacuous 0 KB budget.
final class SystemMetricsTests: XCTestCase {
    func testExecutableSizeFollowsSymlinks() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchMetrics-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let real = directory.appendingPathComponent("blowtorchd")
        let bytes = Data(repeating: 0x41, count: 4096)
        try bytes.write(to: real)

        let link = directory.appendingPathComponent("blowtorchd-link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: real.path)

        XCTAssertEqual(SystemMetrics.executableSizeBytes(atPath: link.path), 4096)
        XCTAssertEqual(
            SystemMetrics.resolvedExecutablePath(link.path),
            real.resolvingSymlinksInPath().path
        )
    }

    func testUnreadablePathMeasuresZero() {
        XCTAssertEqual(SystemMetrics.executableSizeBytes(atPath: "/no/such/blowtorchd"), 0)
    }
}

/// BUG 2: a zero measurement must fail a budget check instead of passing it.
final class CalibrateMeasurementTests: DaemonTestCase {
    func testZeroResidentBinaryFailsTheBudget() throws {
        let daemon = try makeDaemon()
        let check = daemon.residentBinaryCheck(0)

        XCTAssertEqual(check["name"]?.stringValue, "resident_binary")
        XCTAssertEqual(check["pass"]?.boolValue, false, "\(check)")
        XCTAssertTrue(
            check["detail"]?.stringValue?.contains("could not measure") == true,
            "\(check)"
        )
    }

    func testRealResidentBinaryPassesTheBudget() throws {
        let daemon = try makeDaemon()
        let check = daemon.residentBinaryCheck(2_214_144)
        XCTAssertEqual(check["pass"]?.boolValue, true, "\(check)")
    }
}
