import XCTest
@testable import BlowtorchProtocol

final class JSONValueTests: XCTestCase {
    func testRoundTripNestedValue() throws {
        let value: JSONValue = [
            "ok": true,
            "count": 3,
            "ratio": 0.5,
            "name": "torch",
            "items": [1, 2, 3],
            "nothing": nil,
        ]
        let encoded = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: encoded)
        XCTAssertEqual(decoded, value)
    }

    func testAccessorsDoNotLieAboutTypes() {
        let value: JSONValue = ["number": 4, "flag": false, "text": "x"]
        XCTAssertEqual(value["number"]?.intValue, 4)
        XCTAssertEqual(value["number"]?.doubleValue, 4)
        XCTAssertEqual(value["flag"]?.boolValue, false)
        XCTAssertEqual(value["text"]?.stringValue, "x")
        XCTAssertNil(value["text"]?.intValue)
        XCTAssertNil(value["missing"])
    }

    func testNDJSONIsSortedAndSingleLine() throws {
        let line = try NDJSON.encodeLineString(["z": 1, "a": 2])
        XCTAssertEqual(line, "{\"a\":2,\"z\":1}\n")
    }

    func testNDJSONDecodesCRLFAndEmptyError() throws {
        let object = try NDJSON.decodeLine("{\"ok\":true}\r\n")
        XCTAssertEqual(object["ok"]?.boolValue, true)
        XCTAssertThrowsError(try NDJSON.decodeLine("\n")) { error in
            XCTAssertEqual(error as? NDJSONError, .emptyLine)
        }
        XCTAssertThrowsError(try NDJSON.decodeLine("[1,2]")) { error in
            XCTAssertEqual(error as? NDJSONError, .notAnObject)
        }
    }
}

final class WireTests: XCTestCase {
    func testSuccessAndFailureShapes() {
        let success = Wire.success(["session": "4f2a"])
        XCTAssertEqual(success["ok"]?.boolValue, true)
        XCTAssertNil(success["error"])

        let failure = Wire.failure(.notFound, message: "no block b12", hint: "run bt outline")
        XCTAssertEqual(failure["ok"]?.boolValue, false)
        let error = Wire.error(from: failure)
        XCTAssertEqual(error?.code, .notFound)
        XCTAssertEqual(error?.exitCode, .notFound)
        XCTAssertEqual(error?.hint, "run bt outline")
    }

    func testExitCodeTable() {
        XCTAssertEqual(ErrorCode.badArguments.exitCode, .usage)
        XCTAssertEqual(ErrorCode.pageFailure.exitCode, .pageFailure)
        XCTAssertEqual(ErrorCode.timeout.exitCode, .pageFailure)
        XCTAssertEqual(ErrorCode.policyRefused.exitCode, .policyRefused)
        XCTAssertEqual(ErrorCode.daemonUnavailable.exitCode, .daemonUnavailable)
        XCTAssertEqual(ErrorCode.blockNotFound.exitCode, .notFound)
        XCTAssertEqual(ErrorCode.internalError.exitCode, .internalError)
        XCTAssertEqual(ErrorCode.scriptError.exitCode, .pageFailure)
        XCTAssertEqual(ErrorCode.nozzleNotFound.exitCode, .notFound)
        XCTAssertEqual(ErrorCode.archiveInvalid.exitCode, .usage)
    }

    func testRequestRoundTrip() throws {
        let request = WireRequest(verb: "ignite", arguments: ["https://example.com"], options: ["private": true])
        let decoded = try XCTUnwrap(WireRequest(object: request.object))
        XCTAssertEqual(decoded, request)
    }
}

final class TorchConfigTests: XCTestCase {
    func testDefaultsRoundTripThroughJSON() throws {
        let config = TorchConfig()
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(TorchConfig.self, from: data)
        XCTAssertEqual(decoded, config)
        XCTAssertEqual(decoded.damperSeconds, 600)
        XCTAssertTrue(decoded.blockAds)
    }

    func testSetValidatesAndReadsBack() throws {
        var config = TorchConfig()
        try config.set(.double(900), for: "damper_seconds")
        try config.set(.bool(false), for: "block_ads")
        try config.set(.string("markdown"), for: "default_format")
        XCTAssertEqual(try config.value(for: "damper_seconds"), .double(900))
        XCTAssertEqual(try config.value(for: "block_ads"), .bool(false))
        XCTAssertEqual(try config.value(for: "default_format"), .string("markdown"))

        XCTAssertThrowsError(try config.set(.string("yaml"), for: "default_format"))
        XCTAssertThrowsError(try config.set(.int(0), for: "rss_ceiling_bytes"))
        XCTAssertThrowsError(try config.value(for: "not_a_key"))
    }

    func testPerVerbDefaultsUseDottedKeys() throws {
        var config = TorchConfig()
        try config.set(.bool(true), for: "verbs.ignite.private")
        XCTAssertEqual(try config.value(for: "verbs.ignite.private"), .bool(true))
        XCTAssertEqual(try config.value(for: "verbs.ignite"), .object(["private": true]))
        XCTAssertEqual(
            config.verbs["ignite"],
            ["private": true]
        )
    }

    func testValueParserPrefersJSONScalars() {
        XCTAssertEqual(ConfigValueParser.parse("true"), .bool(true))
        XCTAssertEqual(ConfigValueParser.parse("900"), .int(900))
        XCTAssertEqual(ConfigValueParser.parse("1.5"), .double(1.5))
        XCTAssertEqual(ConfigValueParser.parse("example.com"), .string("example.com"))
        XCTAssertEqual(ConfigValueParser.parse("{\"a\":1}"), .string("{\"a\":1}"))
    }
}

final class PathTests: XCTestCase {
    func testEnvironmentOverride() {
        let paths = BlowtorchPaths.standard(environment: [BlowtorchPaths.environmentKey: "/tmp/torch"])
        XCTAssertEqual(paths.root.path, "/tmp/torch")
        XCTAssertEqual(paths.socket.path, "/tmp/torch/run/torch.sock")
        XCTAssertEqual(paths.config.path, "/tmp/torch/config.json")
    }

    func testPhaseThreeAndFourPaths() {
        let paths = BlowtorchPaths(root: URL(fileURLWithPath: "/tmp/torch"))
        XCTAssertEqual(paths.nozzlesDirectory.path, "/tmp/torch/nozzles")
        XCTAssertEqual(paths.bundlesDirectory.path, "/tmp/torch/bundles")
        XCTAssertEqual(paths.keysDirectory.path, "/tmp/torch/keys")
        XCTAssertEqual(paths.ashLog.path, "/tmp/torch/ash.jsonl")
        XCTAssertEqual(paths.nozzleDirectory("research").path, "/tmp/torch/nozzles/research")
    }
}
