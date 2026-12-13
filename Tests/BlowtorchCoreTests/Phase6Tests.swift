import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

final class RobotsTests: XCTestCase {
    private let sample = """
    # global rules
    User-agent: *
    Disallow: /private
    Allow: /private/ok
    Crawl-delay: 2

    User-agent: BlowtorchBot
    Disallow: /bot-only
    """

    func testLongestMatchingRuleWins() {
        let rules = RobotsRules(text: sample, userAgents: ["SomeAgent"])
        XCTAssertTrue(rules.allows("/public"))
        XCTAssertFalse(rules.allows("/private/secret"))
        XCTAssertTrue(rules.allows("/private/ok/page"))
        XCTAssertEqual(rules.crawlDelay, 2)
    }

    func testSpecificAgentGroupOverridesWildcard() {
        let rules = RobotsRules(text: sample, userAgents: ["BlowtorchBot"])
        XCTAssertFalse(rules.allows("/bot-only"))
        // The wildcard disallow does not apply because a specific group matched.
        XCTAssertTrue(rules.allows("/private/secret"))
    }

    func testWildcardAndEndAnchor() {
        let rules = RobotsRules(
            text: "User-agent: *\nDisallow: /*.pdf$\nDisallow: /tmp/*",
            userAgents: []
        )
        XCTAssertFalse(rules.allows("/docs/report.pdf"))
        XCTAssertTrue(rules.allows("/docs/report.pdf?download=1"))
        XCTAssertFalse(rules.allows("/tmp/x/y"))
        XCTAssertTrue(rules.allows("/other"))
    }

    func testEmptyDisallowAllowsEverything() {
        let rules = RobotsRules(text: "User-agent: *\nDisallow:", userAgents: [])
        XCTAssertTrue(rules.isEmpty)
        XCTAssertTrue(rules.allows("/anything"))
    }
}

final class RefractoryTests: XCTestCase {
    func testDownloadDenyByExtension() {
        let zip = URL(string: "https://example.com/archive.zip")!
        XCTAssertTrue(DownloadPolicy.denied(url: zip, contentType: nil, allow: []))
        XCTAssertFalse(DownloadPolicy.denied(url: zip, contentType: nil, allow: ["zip"]))
        let page = URL(string: "https://example.com/index.html")!
        XCTAssertFalse(DownloadPolicy.denied(url: page, contentType: nil, allow: []))
    }

    func testDownloadDenyByContentType() {
        let url = URL(string: "https://example.com/download")!
        XCTAssertTrue(DownloadPolicy.denied(url: url, contentType: "application/zip", allow: []))
        XCTAssertFalse(DownloadPolicy.denied(url: url, contentType: "application/zip", allow: ["zip"]))
        XCTAssertFalse(DownloadPolicy.denied(url: url, contentType: "text/html", allow: []))
    }

    func testExtensionNormalization() {
        XCTAssertEqual(DownloadPolicy.normalizeExtension(".ZIP"), "zip")
        XCTAssertEqual(DownloadPolicy.normalizeExtension("zip"), "zip")
    }

    func testTemperBreachOrderAndShape() {
        let ceilings = TemperCeilings(rssBytes: 1000, cpuPercent: 10, wallSeconds: 1)
        let breach = Temper.breach(ceilings, rssBytes: 2000, cpuPercent: 50, wallSeconds: 2)
        XCTAssertEqual(breach?.metric, "rss")
        XCTAssertEqual(breach?.value, 2000)
        XCTAssertEqual(breach?.ceiling, 1000)
        XCTAssertNotNil(breach?.jsonObject)

        XCTAssertNil(Temper.breach(ceilings, rssBytes: 10, cpuPercent: 5, wallSeconds: 0.5))
        XCTAssertEqual(
            Temper.breach(ceilings, rssBytes: 10, cpuPercent: 50, wallSeconds: 0.5)?.metric,
            "cpu"
        )
        XCTAssertEqual(
            Temper.breach(ceilings, rssBytes: 10, cpuPercent: 5, wallSeconds: 5)?.metric,
            "wall"
        )
    }

    func testCeilingsFromOptions() {
        let ceilings = TemperCeilings.from(options: [
            "rss_bytes": .int(64 * 1024 * 1024),
            "cpu_percent": .double(10),
            "wall_seconds": .double(8),
        ])
        XCTAssertEqual(ceilings.rssBytes, 64 * 1024 * 1024)
        XCTAssertEqual(ceilings.cpuPercent, 10)
        XCTAssertEqual(ceilings.wallSeconds, 8)
        XCTAssertFalse(ceilings.isEmpty)
        XCTAssertTrue(TemperCeilings().isEmpty)
    }
}

final class QuenchStoreTests: XCTestCase {
    private func makeStore() -> (QuenchStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuenchStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (QuenchStore(directory: root), root)
    }

    func testSaveLoadListAndDrop() throws {
        let (store, _) = makeStore()
        let snapshot = QuenchSnapshot(
            name: "checkout",
            session: "4f2a",
            url: "https://example.com/cart",
            title: "Cart",
            html: "<html><body>cart</body></html>",
            controls: [QuenchControl(type: "text", value: "jane", checked: false)],
            scrollX: 0,
            scrollY: 120,
            history: ["https://example.com", "https://example.com/cart"],
            historyIndex: 1,
            nozzle: "travel",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let url = try store.save(snapshot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(store.load("checkout"), snapshot)

        let list = store.list()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.name, "checkout")
        XCTAssertEqual(list.first?.history, 2)
        XCTAssertEqual(list.first?.historyIndex, 1)

        XCTAssertTrue(store.drop("checkout"))
        XCTAssertNil(store.load("checkout"))
        XCTAssertFalse(store.drop("checkout"))
    }

    func testRejectsInvalidNames() {
        let (store, _) = makeStore()
        XCTAssertThrowsError(try store.save(QuenchSnapshot(
            name: "../escape",
            session: "x",
            url: "https://example.com",
            title: "x",
            html: "<html></html>"
        )))
        XCTAssertNil(store.load("../escape"))
    }
}

final class FlueTests: XCTestCase {
    func testBlockRuleIsValidWebKitJSON() throws {
        let json = Flue.blockRuleJSON(pattern: "*ads.example.com*")
        let data = Data(json.utf8)
        let value = try JSONDecoder().decode(JSONValue.self, from: data)
        let rules = try XCTUnwrap(value.arrayValue)
        XCTAssertEqual(rules.count, 1)
        let trigger = try XCTUnwrap(rules[0]["trigger"]?.objectValue)
        XCTAssertTrue(trigger["url-filter"]?.stringValue?.contains("ads\\.example\\.com") == true)
        XCTAssertEqual(rules[0]["action"]?["type"]?.stringValue, "block")
    }

    func testMockPatternMatching() {
        let url = URL(string: "https://example.com/checkout?x=1")!
        XCTAssertTrue(Flue.matches(url, pattern: "*checkout*"))
        XCTAssertFalse(Flue.matches(url, pattern: "*search*"))
    }

    func testHeaderParsing() {
        let header = Flue.parseHeader("X-Work: yes")
        XCTAssertEqual(header?.name, "X-Work")
        XCTAssertEqual(header?.value, "yes")
        XCTAssertNil(Flue.parseHeader("nonsense"))
    }
}

final class FlameTimingTests: XCTestCase {
    func testMergesNetworkProbeIntoNavigationTiming() {
        let navigation = NavigationTiming(textMs: 200, domReadyMs: 120, settledMs: 220)
        let network = NetworkTiming(dnsMs: 4, connectMs: 21, tlsMs: 38, ttfbMs: 96, totalMs: 100)
        let flame = FlameTiming(navigation: navigation, network: network)
        XCTAssertEqual(flame.dnsMs, 4)
        XCTAssertEqual(flame.connectMs, 21)
        XCTAssertEqual(flame.tlsMs, 38)
        XCTAssertEqual(flame.ttfbMs, 96)
        XCTAssertEqual(flame.textMs, 200)
        XCTAssertEqual(flame.domReadyMs, 120)
        XCTAssertEqual(flame.probe, "urlsession")
        XCTAssertEqual(flame.phases().count, 7)
        XCTAssertEqual(flame.jsonObject()["text_ms"], .int(200))
    }

    func testFallsBackToWebKitPhases() {
        let navigation = NavigationTiming(ttfbMs: 50, textMs: 90)
        let flame = FlameTiming(navigation: navigation, network: nil)
        XCTAssertEqual(flame.ttfbMs, 50)
        XCTAssertEqual(flame.probe, "webkit")
    }
}
