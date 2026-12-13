import BlowtorchProtocol
import XCTest
@testable import bt

final class ArgumentParserTests: XCTestCase {
    func testParsesVerbArgumentsAndGlobals() throws {
        let invocation = try ArgumentParser.parse([
            "ignite", "example.com", "--json", "--private", "--timeout", "250ms",
        ])
        XCTAssertEqual(invocation.verb, "ignite")
        XCTAssertEqual(invocation.arguments, ["example.com"])
        XCTAssertEqual(invocation.global.format, .json)
        XCTAssertTrue(invocation.flag("--private"))
        XCTAssertEqual(invocation.global.timeout, 0.25)
    }

    func testParsesEqualsSyntaxAndDefaultsToHumanOnTTY() throws {
        let invocation = try ArgumentParser.parse(["ps", "--format=markdown"])
        XCTAssertEqual(invocation.global.format, .markdown)
        XCTAssertEqual(invocation.global.effectiveFormat(stdoutIsTTY: true), .markdown)
        XCTAssertEqual(GlobalOptions().effectiveFormat(stdoutIsTTY: false), .json)
        XCTAssertEqual(GlobalOptions().effectiveFormat(stdoutIsTTY: true), .human)
    }

    func testRejectsUnknownFlagsAndMissingValues() {
        XCTAssertThrowsError(try ArgumentParser.parse(["ps", "--wat"]))
        XCTAssertThrowsError(try ArgumentParser.parse(["logs", "--lines"]))
        XCTAssertThrowsError(try ArgumentParser.parse(["--format", "yaml", "ps"]))
    }

    func testParsesBeamAndPilotLightFlags() throws {
        let find = try ArgumentParser.parse([
            "find", "4f2a", "refund", "--regex", "--max", "5", "--cursor", "b9",
        ])
        XCTAssertTrue(find.flag("--regex"))
        XCTAssertEqual(find.value("--max"), "5")
        XCTAssertEqual(find.value("--cursor"), "b9")
        XCTAssertEqual(find.arguments, ["4f2a", "refund"])

        let press = try ArgumentParser.parse(["press", "4f2a", "enter", "--on", "b3"])
        XCTAssertEqual(press.value("--on"), "b3")
        XCTAssertEqual(press.arguments, ["4f2a", "enter"])

        let damper = try ArgumentParser.parse(["damper", "--set", "15m"])
        XCTAssertEqual(damper.value("--set"), "15m")

        let read = try ArgumentParser.parse(["read", "https://example.com", "--refresh", "--format", "text"])
        XCTAssertTrue(read.flag("--refresh"))
        XCTAssertEqual(read.global.format, .text)
    }

    func testDurations() {
        XCTAssertEqual(ArgumentParser.parseDuration("8s"), 8)
        XCTAssertEqual(ArgumentParser.parseDuration("250ms"), 0.25)
        XCTAssertEqual(ArgumentParser.parseDuration("2m"), 120)
        XCTAssertEqual(ArgumentParser.parseDuration("1.5"), 1.5)
        XCTAssertNil(ArgumentParser.parseDuration("soon"))
    }
}

final class DocumentationTests: XCTestCase {
    func testBeamVerbsAreRegistered() {
        let expected = [
            "read", "outline", "find", "click", "fill", "press", "select",
            "upload", "wait-for", "back", "forward", "reload", "goto", "look",
            "damper", "ember", "preheat",
        ]
        for verb in expected {
            XCTAssertNotNil(CommandTable.spec(for: verb), "missing spec for \(verb)")
        }
    }

    func testHelpListsEveryVerbAndGlobalFlag() {
        let overview = Help.overview()
        for verb in CommandTable.names {
            XCTAssertTrue(overview.contains(verb), "missing \(verb) in help")
        }
        for flag in CommandTable.globalFlags {
            XCTAssertTrue(overview.contains(flag.flag), "missing \(flag.flag) in help")
        }
    }

    func testPerVerbHelpHasUsageExampleAndExitCodes() {
        for verb in CommandTable.verbs {
            let text = Help.text(for: verb.name)
            XCTAssertTrue(text.contains(verb.usage))
            XCTAssertTrue(text.contains(verb.example))
            XCTAssertTrue(text.contains("exit codes:"))
        }
    }

    func testCompletionsCoverEveryVerbAndShell() {
        for shell in Completions.shells {
            let script = try? XCTUnwrap(Completions.script(for: shell))
            for verb in CommandTable.names {
                XCTAssertTrue(script?.contains(verb) == true, "\(shell) missing \(verb)")
            }
        }
        XCTAssertNil(Completions.script(for: "powershell"))
    }
}

final class CLITests: XCTestCase {
    func testOfflineCommandsDoNotNeedADaemon() {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("BTCliTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let paths = BlowtorchPaths(root: home)

        XCTAssertEqual(CLI.run(arguments: ["help"], paths: paths, stdoutIsTTY: false), 0)
        XCTAssertEqual(CLI.run(arguments: ["help", "ignite"], paths: paths, stdoutIsTTY: false), 0)
        XCTAssertEqual(CLI.run(arguments: ["--version"], paths: paths, stdoutIsTTY: false), 0)
        XCTAssertEqual(CLI.run(arguments: ["completions", "fish"], paths: paths, stdoutIsTTY: false), 0)
        XCTAssertEqual(CLI.run(arguments: [], paths: paths, stdoutIsTTY: false), 1)
        XCTAssertEqual(CLI.run(arguments: ["completions", "tcsh"], paths: paths, stdoutIsTTY: false), 1)
        XCTAssertEqual(CLI.run(arguments: ["nonsense"], paths: paths, stdoutIsTTY: false), 1)
    }
}
