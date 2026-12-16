import BlowtorchClient
import BlowtorchProtocol
import XCTest
@testable import bt
@testable import bt

final class DaemonLauncherTests: XCTestCase {
    func testLocateFindsRuntimeInApplicationSupport() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchLauncher-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("home", isDirectory: true)
        let macOS = home
            .appendingPathComponent(
                "Library/Application Support/Blowtorch/blowtorchd.app/Contents/MacOS",
                isDirectory: true
            )
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)

        let daemon = macOS.appendingPathComponent("blowtorchd")
        FileManager.default.createFile(atPath: daemon.path, contents: Data("#!/bin/sh\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: daemon.path)

        let found = DaemonLauncher.locate(
            executable: root.appendingPathComponent("bin/bt"),
            environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        )

        XCTAssertEqual(found?.path, daemon.path)
    }

    func testLocateFindsLegacyApplicationBundle() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchLauncher-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("home", isDirectory: true)
        let macOS = home
            .appendingPathComponent("Applications/blowtorchd.app/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)

        let daemon = macOS.appendingPathComponent("blowtorchd")
        FileManager.default.createFile(atPath: daemon.path, contents: Data("#!/bin/sh\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: daemon.path)

        let bin = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let bt = bin.appendingPathComponent("bt")
        FileManager.default.createFile(atPath: bt.path, contents: Data("#!/bin/sh\n".utf8))

        let found = DaemonLauncher.locate(
            executable: bt,
            environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        )

        XCTAssertEqual(found?.path, daemon.path)
    }

    func testExplicitApplicationDirectoriesTakePrecedenceOverDefault() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchLauncher-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        let macOS = applications.appendingPathComponent("blowtorchd.app/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let daemon = macOS.appendingPathComponent("blowtorchd")
        FileManager.default.createFile(atPath: daemon.path, contents: Data("#!/bin/sh\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: daemon.path)

        let found = DaemonLauncher.locate(
            executable: root.appendingPathComponent("bt"),
            environment: ["HOME": root.path, "PATH": ""],
            applicationDirectories: [applications]
        )
        XCTAssertEqual(found?.path, daemon.path)
    }
}

/// BUG 4: `--timeout` is the in-page deadline for navigation verbs, so the
/// client socket deadline must be strictly larger to report the right failure.
final class ClientDeadlineTests: XCTestCase {
    func testIgniteClientDeadlineExceedsNavigationDeadline() throws {
        let invocation = try ArgumentParser.parse(["ignite", "example.com", "--timeout", "30s"])
        XCTAssertEqual(invocation.global.timeout, 30)

        let navigation = CLI.forwardedDeadline(for: invocation, verb: "ignite")
        let client = CLI.clientTimeout(for: invocation, verb: "ignite")

        XCTAssertEqual(navigation, 30)
        XCTAssertGreaterThan(client, navigation ?? 0)
    }

    func testDefaultIgniteDeadlinesAlsoLeaveClientHeadroom() throws {
        let invocation = try ArgumentParser.parse(["ignite", "example.com"])
        let navigation = CLI.forwardedDeadline(for: invocation, verb: "ignite")
        let client = CLI.clientTimeout(for: invocation, verb: "ignite")

        XCTAssertEqual(navigation, 30)
        XCTAssertGreaterThan(client, navigation ?? 0)
    }

    func testNonNavigationVerbKeepsTheUserDeadline() throws {
        let invocation = try ArgumentParser.parse(["ps", "--timeout", "2s"])
        XCTAssertEqual(CLI.clientTimeout(for: invocation, verb: "ps"), 2)
    }
}
