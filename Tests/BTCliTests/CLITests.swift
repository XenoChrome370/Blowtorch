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

    func testParsesPhaseThreeAndFourFlags() throws {
        let ignite = try ArgumentParser.parse(["ignite", "example.com", "--nozzle", "research", "--blue"])
        XCTAssertEqual(ignite.value("--nozzle"), "research")
        XCTAssertTrue(ignite.flag("--blue"))

        let spark = try ArgumentParser.parse(["spark", "4f2a", "document.title", "--allow-net"])
        XCTAssertTrue(spark.flag("--allow-net"))
        XCTAssertEqual(spark.arguments, ["4f2a", "document.title"])

        let solder = try ArgumentParser.parse(["solder", "4f2a", "--to", "./bundle"])
        XCTAssertEqual(solder.value("--to"), "./bundle")

        let export = try ArgumentParser.parse(["export-nozzle", "research", "--to", "r.btnozzle"])
        XCTAssertEqual(export.arguments, ["research"])
        XCTAssertEqual(export.value("--to"), "r.btnozzle")

        let cookies = try ArgumentParser.parse(["cookies", "4f2a", "set", "sid", "abc", "--domain", "example.com"])
        XCTAssertEqual(cookies.value("--domain"), "example.com")

        let headers = try ArgumentParser.parse(["headers", "4f2a", "--reveal"])
        XCTAssertTrue(headers.flag("--reveal"))
    }

    func testEvalIsAnAliasForSpark() {
        XCTAssertEqual(CommandTable.canonical("eval"), "spark")
        XCTAssertEqual(CommandTable.spec(for: "eval")?.name, "spark")
        let invocation = try? ArgumentParser.parse(["eval", "4f2a", "1 + 1"])
        XCTAssertEqual(CommandTable.canonical(invocation?.verb ?? ""), "spark")
    }

    func testParsesPhaseFiveToSevenFlags() throws {
        let ignite = try ArgumentParser.parse([
            "ignite", "example.com",
            "--rss", "64mb", "--cpu", "10%", "--wall", "8s",
            "--block", "*ads*", "--block", "*track*",
            "--mock", "*checkout*=./fixture.html",
            "--header", "X-Work: yes", "--header", "X-Env: test",
            "--ignore-robots", "--allow-download", "zip",
        ])
        XCTAssertEqual(ignite.repeated("--block"), ["*ads*", "*track*"])
        XCTAssertEqual(ignite.repeated("--header"), ["X-Work: yes", "X-Env: test"])
        XCTAssertEqual(ignite.value("--mock"), "*checkout*=./fixture.html")
        XCTAssertTrue(ignite.flag("--ignore-robots"))
        XCTAssertEqual(ignite.repeated("--allow-download"), ["zip"])

        let flicker = try ArgumentParser.parse(["flicker", "4f2a", "--since", "abc123"])
        XCTAssertEqual(flicker.value("--since"), "abc123")

        let fetch = try ArgumentParser.parse(["fetch", "https://e.com/f.zip", "--to", "./f.zip", "--force"])
        XCTAssertEqual(fetch.value("--to"), "./f.zip")
        XCTAssertTrue(fetch.flag("--force"))

        let quench = try ArgumentParser.parse(["quench", "4f2a", "--as", "checkout", "--keep"])
        XCTAssertEqual(quench.value("--as"), "checkout")
        XCTAssertTrue(quench.flag("--keep"))

        let thaw = try ArgumentParser.parse(["thaw", "checkout", "--nozzle", "travel"])
        XCTAssertEqual(thaw.value("--nozzle"), "travel")

        let watch = try ArgumentParser.parse(["watch", "4f2a", "--interval", "500ms"])
        XCTAssertEqual(watch.value("--interval"), "500ms")
    }

    func testByteSizeAndPercentParsing() {
        XCTAssertEqual(ArgumentParser.parseByteSize("64mb"), 64 * 1024 * 1024)
        XCTAssertEqual(ArgumentParser.parseByteSize("1gb"), 1 << 30)
        XCTAssertEqual(ArgumentParser.parseByteSize("1024"), 1024)
        XCTAssertNil(ArgumentParser.parseByteSize("plenty"))
        XCTAssertEqual(ArgumentParser.parsePercent("10%"), 10)
        XCTAssertEqual(ArgumentParser.parsePercent("25"), 25)
        XCTAssertNil(ArgumentParser.parsePercent("hot"))
    }
}

final class DocumentationTests: XCTestCase {
    func testBeamVerbsAreRegistered() {
        let expected = [
            "read", "outline", "find", "click", "fill", "press", "select",
            "upload", "wait-for", "back", "forward", "reload", "goto", "look",
            "damper", "ember", "preheat", "spark", "solder", "fume", "nozzle",
            "export-nozzle", "import-nozzle", "cookies", "storage", "headers",
            "flicker", "ash", "quench", "thaw", "gauge", "fetch", "flame",
            "watch", "run", "mcp", "locate", "act", "forms", "monitor",
            "collect", "diagnose", "approvals", "memory",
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

    func testNewVerbsHelpWorksOffline() {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("BTCliTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let paths = BlowtorchPaths(root: home)
        for verb in ["flicker", "ash", "quench", "thaw", "gauge", "fetch", "flame", "watch", "run", "mcp", "locate", "act", "forms", "monitor", "collect", "diagnose", "approvals", "memory"] {
            XCTAssertEqual(CLI.run(arguments: ["help", verb], paths: paths, stdoutIsTTY: false), 0, verb)
        }
    }
}

final class MCPTests: XCTestCase {
    private func sender(recording captured: @escaping (WireRequest) -> Void) -> MCP.Sender {
        { request in
            captured(request)
            return Wire.success([
                "session": .string("4f2a"),
                "echo": .string(request.verb),
            ])
        }
    }

    func testInitializeAdvertisesTools() throws {
        let response = MCP.handle(
            ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2024-11-05"]],
            send: sender { _ in }
        )
        let result = try XCTUnwrap(response?["result"]?.objectValue)
        XCTAssertEqual(result["serverInfo"]?["name"]?.stringValue, "blowtorch")
        XCTAssertEqual(result["protocolVersion"]?.stringValue, "2024-11-05")
        XCTAssertNotNil(result["capabilities"]?["tools"])
    }

    func testToolsListNamesTheAgentSurface() throws {
        let response = MCP.handle(
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"],
            send: sender { _ in }
        )
        let tools = try XCTUnwrap(response?["result"]?["tools"]?.arrayValue)
        let names = tools.compactMap { $0["name"]?.stringValue }
        XCTAssertEqual(
            names,
            [
                "ignite", "beam", "outline", "find", "locate", "act", "forms",
                "monitor", "collect", "diagnose", "memory", "click", "fill",
                "press", "select", "wait_for", "back", "forward", "reload",
                "goto", "look", "flicker", "snuff",
            ]
        )
        for tool in tools {
            XCTAssertEqual(tool["inputSchema"]?["type"]?.stringValue, "object")
        }
    }

    func testBrowserToolsMapToDaemonVerbs() throws {
        let cases: [(String, JSONObject, String, [String], JSONObject)] = [
            ("beam", ["session": "4f2a", "max": 12, "cursor": "next", "refresh": true],
             "read", ["4f2a"], ["max": 12, "cursor": "next", "refresh": true]),
            ("outline", ["session": "4f2a"], "outline", ["4f2a"], [:]),
            ("find", ["session": "4f2a", "text": "refund", "regex": true, "max": 5],
             "find", ["4f2a", "refund"], ["regex": true, "max": 5]),
            ("click", ["session": "4f2a", "block": "b2"], "click", ["4f2a", "b2"], [:]),
            ("fill", ["session": "4f2a", "block": "b3", "text": "hello"],
             "fill", ["4f2a", "b3", "hello"], [:]),
            ("press", ["session": "4f2a", "key": "Enter", "on": "b3"],
             "press", ["4f2a", "Enter"], ["on": "b3"]),
            ("select", ["session": "4f2a", "block": "b4", "option": "Blue"],
             "select", ["4f2a", "b4", "Blue"], [:]),
            ("wait_for", ["session": "4f2a", "text": "Results", "timeout_ms": 4000, "poll_ms": 100],
             "wait-for", ["4f2a", "Results"], ["timeout_ms": 4000, "poll_ms": 100]),
            ("back", ["session": "4f2a"], "back", ["4f2a"], [:]),
            ("forward", ["session": "4f2a"], "forward", ["4f2a"], [:]),
            ("reload", ["session": "4f2a"], "reload", ["4f2a"], [:]),
            ("goto", ["session": "4f2a", "url": "https://example.com"],
             "goto", ["4f2a", "https://example.com"], [:]),
            ("flicker", ["session": "4f2a", "since": "hash"], "flicker", ["4f2a"], ["since": "hash"]),
            ("locate", ["session": "4f2a", "role": "button", "name": "Sign in", "fuzzy": true],
             "locate", ["4f2a"], ["role": "button", "name": "Sign in", "fuzzy": true]),
            ("act", ["session": "4f2a", "role": "button", "name": "Sign in", "action": "click"],
             "act", ["4f2a"], ["role": "button", "name": "Sign in", "action": "click"]),
            ("forms", ["session": "4f2a", "form": "f0"], "forms", ["4f2a"], ["form": "f0"]),
            ("monitor", ["session": "4f2a", "until_text": "Done", "poll_ms": 100],
             "monitor", ["4f2a"], ["until_text": "Done", "poll_ms": 100]),
            ("collect", ["urls": ["https://a.test", "https://b.test"], "concurrency": 2],
             "collect", ["https://a.test", "https://b.test"], ["concurrency": 2]),
            ("diagnose", ["session": "4f2a"], "diagnose", ["4f2a"], [:]),
            ("memory", ["action": "list"], "memory", ["list"], ["all": false]),
        ]

        for (name, arguments, verb, expectedArguments, expectedOptions) in cases {
            var captured: WireRequest?
            let response = MCP.handle(
                [
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": ["name": .string(name), "arguments": .object(arguments)],
                ],
                send: sender { captured = $0 }
            )
            XCTAssertEqual(captured?.verb, verb, name)
            XCTAssertEqual(captured?.arguments, expectedArguments, name)
            XCTAssertEqual(captured?.options, expectedOptions, name)
            let result = try XCTUnwrap(response?["result"]?.objectValue)
            XCTAssertEqual(result["isError"]?.boolValue, false, name)
        }
    }

    func testLookReturnsNativeImageContent() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("MCPTests-\(UUID().uuidString)", isDirectory: true)
        let paths = BlowtorchPaths(root: home)
        try paths.createDirectories()
        defer { try? FileManager.default.removeItem(at: home) }

        let png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        let file = paths.looksDirectory.appendingPathComponent("4f2a-1.png")
        try png.write(to: file)
        var captured: WireRequest?
        let response = MCP.handle(
            [
                "jsonrpc": "2.0",
                "id": 5,
                "method": "tools/call",
                "params": [
                    "name": "look",
                    "arguments": ["session": "4f2a", "full": true],
                ],
            ],
            send: { request in
                captured = request
                return Wire.success(["path": .string(file.path), "width": .int(1), "height": .int(1)])
            },
            paths: paths
        )

        XCTAssertEqual(captured?.verb, "look")
        XCTAssertEqual(captured?.options, ["full": .bool(true)])
        let result = try XCTUnwrap(response?["result"]?.objectValue)
        let content = try XCTUnwrap(result["content"]?.arrayValue)
        let image = try XCTUnwrap(content.last?.objectValue)
        XCTAssertEqual(image["type"]?.stringValue, "image")
        XCTAssertEqual(image["mimeType"]?.stringValue, "image/png")
        let encoded = try XCTUnwrap(image["data"]?.stringValue)
        let decoded = try XCTUnwrap(Data(base64Encoded: encoded))
        XCTAssertEqual(decoded, png)
    }

    func testLookRejectsScreenshotPathsOutsideLooksDirectory() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("MCPTests-\(UUID().uuidString)", isDirectory: true)
        let paths = BlowtorchPaths(root: home)
        try paths.createDirectories()
        defer { try? FileManager.default.removeItem(at: home) }
        let outside = home.appendingPathComponent("outside.png")
        try Data([1]).write(to: outside)

        let response = MCP.handle(
            [
                "jsonrpc": "2.0",
                "id": 6,
                "method": "tools/call",
                "params": ["name": "look", "arguments": ["session": "4f2a"]],
            ],
            send: { _ in Wire.success(["path": .string(outside.path)]) },
            paths: paths
        )
        let result = try XCTUnwrap(response?["result"]?.objectValue)
        XCTAssertEqual(result["isError"]?.boolValue, true)
    }

    func testToolErrorIsReportedAsData() throws {
        let response = MCP.handle(
            [
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/call",
                "params": ["name": "snuff", "arguments": .object([:])],
            ],
            send: sender { _ in }
        )
        let result = try XCTUnwrap(response?["result"]?.objectValue)
        XCTAssertEqual(result["isError"]?.boolValue, true)
    }

    func testNotificationHasNoResponse() {
        XCTAssertNil(MCP.handle(
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            send: sender { _ in }
        ))
    }
}
