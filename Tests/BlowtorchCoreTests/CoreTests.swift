import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

final class URLNormalizationTests: XCTestCase {
    @MainActor
    func testAddsHTTPSAndKeepsPaths() {
        XCTAssertEqual(
            Daemon.normalizeURL("example.com/path")?.absoluteString,
            "https://example.com/path"
        )
        XCTAssertEqual(
            Daemon.normalizeURL(" http://example.com/ ")?.absoluteString,
            "http://example.com/"
        )
    }

    @MainActor
    func testRejectsNonWebInput() {
        XCTAssertNil(Daemon.normalizeURL(""))
        XCTAssertNil(Daemon.normalizeURL("mailto:someone@example.com"))
        XCTAssertNil(Daemon.normalizeURL("file:///tmp/page.html"))
        XCTAssertNil(Daemon.normalizeURL("https://"))
    }
}

final class ConfigStoreTests: XCTestCase {
    func testCreatesDefaultsThenReadsWritesAndResets() throws {
        let root = temporaryDirectory()
        let paths = BlowtorchPaths(root: root)
        let log = TorchLog(url: paths.log)
        let store = ConfigStore(paths: paths, log: log)

        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.config.path))
        XCTAssertEqual(store.config, TorchConfig())

        let applied = try store.set(.double(1200), for: "damper_seconds")
        XCTAssertEqual(applied, .double(1200))
        XCTAssertEqual(store.config.damperSeconds, 1200)

        let permissions = try FileManager.default.attributesOfItem(atPath: paths.config.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)

        let reloaded = ConfigStore(paths: paths, log: log)
        XCTAssertEqual(reloaded.config.damperSeconds, 1200)

        try store.reset()
        XCTAssertEqual(store.config, TorchConfig())
    }

    func testBadConfigKeepsLastGoodValueAndReportsError() throws {
        let root = temporaryDirectory()
        let paths = BlowtorchPaths(root: root)
        let log = TorchLog(url: paths.log)
        let store = ConfigStore(paths: paths, log: log)
        _ = try store.set(.double(30), for: "damper_seconds")

        try Data("{ not json".utf8).write(to: paths.config)
        store.reload()

        XCTAssertEqual(store.config.damperSeconds, 30)
        XCTAssertTrue(store.hasLoadError)
    }

    private func temporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchCoreTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }
}

final class EngineFactsTests: XCTestCase {
    @MainActor
    func testWebKitVersionIsReported() {
        XCTAssertTrue(SystemMetrics.webKitVersion().hasPrefix("WebKit "))
    }

    @MainActor
    func testEmbeddedFallbackRulesParse() throws {
        let data = Data(ContentRuleStore.embeddedFallbackJSON.utf8)
        let rules = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        XCTAssertEqual(rules?.count, 15)
    }

    func testTimingShape() {
        let timing = NavigationTiming(ttfbMs: 10, textMs: 20)
        XCTAssertEqual(timing.jsonObject()["text_ms"], .int(20))
        XCTAssertEqual(timing.jsonObject()["dns_ms"], .int(0))
    }
}
