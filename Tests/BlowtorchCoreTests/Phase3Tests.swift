import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

final class NozzleStoreTests: XCTestCase {
    private func makeStore() -> (NozzleStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NozzleStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = BlowtorchPaths(root: root)
        return (NozzleStore(paths: paths), root)
    }

    func testCreateLoadListAndRemove() throws {
        let (store, root) = makeStore()
        let identity = try store.create(
            name: "research",
            userAgent: "ExampleBot/1.0",
            proxy: "http://localhost:8080",
            headers: ["X-Work": "yes"]
        )
        XCTAssertEqual(identity.name, "research")
        XCTAssertEqual(identity.userAgent, "ExampleBot/1.0")
        XCTAssertEqual(identity.proxy, "http://localhost:8080")
        XCTAssertEqual(identity.headers, ["X-Work": "yes"])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("nozzles/research/nozzle.json").path
        ))

        let loaded = try XCTUnwrap(store.load("research"))
        XCTAssertEqual(loaded.identifier, identity.identifier)
        XCTAssertEqual(store.list().map(\.name), ["research"])

        XCTAssertThrowsError(try store.create(name: "research")) { error in
            XCTAssertEqual(error as? NozzleError, .exists("research"))
        }
        XCTAssertTrue(store.remove("research"))
        XCTAssertNil(store.load("research"))
        XCTAssertFalse(store.remove("research"))
    }

    func testSyntheticAndInvalidNames() throws {
        let (store, _) = makeStore()
        XCTAssertNil(try store.resolve("default"))
        XCTAssertNil(try store.resolve("none"))
        XCTAssertThrowsError(try store.create(name: "../escape")) { error in
            XCTAssertEqual(error as? NozzleError, .invalidName("../escape"))
        }
        XCTAssertThrowsError(try store.create(name: "default")) { error in
            XCTAssertEqual(error as? NozzleError, .protectedName("default"))
        }
        // First use of a named nozzle creates it, per the roadmap.
        let created = try XCTUnwrap(try store.resolve("travel"))
        XCTAssertEqual(created.name, "travel")
        XCTAssertNotNil(store.load("travel"))
    }

    func testBlueFlagRoundTripsThroughDisk() throws {
        let (store, _) = makeStore()
        _ = try store.create(name: "ephemeral", blue: true)
        let reloaded = try XCTUnwrap(store.load("ephemeral"))
        XCTAssertTrue(reloaded.blue)
    }
}

final class SolderTests: XCTestCase {
    private func fetcher(_ table: [String: SolderFetched]) -> Solder.Fetcher {
        { url in table[url.absoluteString] }
    }

    private let html = """
    <html><head>
      <link rel="stylesheet" href="/style.css">
      <style>.hero { background: url('/img/bg.png'); }</style>
    </head><body>
      <img src="img/logo.png">
      <script src="app.js"></script>
    </body></html>
    """

    private var table: [String: SolderFetched] {
        [
            "https://example.com/style.css": SolderFetched(
                data: Data("@font-face{src:url(/font/x.woff2)} body{color:red}".utf8),
                contentType: "text/css"
            ),
            "https://example.com/img/bg.png": SolderFetched(data: Data([1, 2, 3]), contentType: "image/png"),
            "https://example.com/img/logo.png": SolderFetched(data: Data([4, 5]), contentType: "image/png"),
            "https://example.com/font/x.woff2": SolderFetched(data: Data([6]), contentType: "font/woff2"),
            "https://example.com/app.js": SolderFetched(data: Data("console.log(1)".utf8), contentType: "text/javascript"),
        ]
    }

    func testInlinesCSSFontsImagesAndScripts() async throws {
        let base = try XCTUnwrap(URL(string: "https://example.com/page"))
        let outcome = await Solder.bundle(
            html: html,
            baseURL: base,
            title: "Example",
            fetcher: fetcher(table)
        )

        XCTAssertFalse(outcome.html.contains("href=\"/style.css\""))
        XCTAssertTrue(outcome.html.contains("<style data-bt-href=\"https://example.com/style.css\">"))
        XCTAssertTrue(outcome.html.contains("data:image/png;base64,"))
        XCTAssertTrue(outcome.html.contains("data:font/woff2;base64,"))
        XCTAssertFalse(outcome.html.contains("src=\"img/logo.png\""))
        XCTAssertFalse(outcome.html.contains("src=\"app.js\""))
        XCTAssertTrue(outcome.html.contains("console.log(1)"))

        XCTAssertEqual(outcome.manifest.version, 1)
        XCTAssertEqual(outcome.manifest.title, "Example")
        XCTAssertEqual(outcome.manifest.url, "https://example.com/page")
        XCTAssertEqual(outcome.manifest.assets.count, 5)
        XCTAssertEqual(outcome.manifest.assets.map(\.url), outcome.manifest.assets.map(\.url).sorted())
        XCTAssertTrue(outcome.manifest.assets.allSatisfy { $0.status == "inlined" })
        XCTAssertTrue(outcome.manifest.assets.allSatisfy { !$0.sha256.isEmpty })
        XCTAssertEqual(outcome.manifest.sha256.count, 64)
    }

    func testRunsAreDeterministic() async throws {
        let base = try XCTUnwrap(URL(string: "https://example.com/page"))
        let first = await Solder.bundle(html: html, baseURL: base, title: "Example", fetcher: fetcher(table))
        let second = await Solder.bundle(html: html, baseURL: base, title: "Example", fetcher: fetcher(table))
        XCTAssertEqual(first.html, second.html)
        XCTAssertEqual(first.manifest, second.manifest)
    }

    func testFailedAssetStaysExternalAndIsRecorded() async throws {
        let base = try XCTUnwrap(URL(string: "https://example.com/page"))
        var partial = table
        partial.removeValue(forKey: "https://example.com/img/logo.png")
        let outcome = await Solder.bundle(html: html, baseURL: base, title: "Example", fetcher: fetcher(partial))

        XCTAssertTrue(outcome.html.contains("src=\"img/logo.png\""))
        let logo = try XCTUnwrap(outcome.manifest.assets.first { $0.url == "https://example.com/img/logo.png" })
        XCTAssertEqual(logo.status, "failed")
        XCTAssertEqual(logo.bytes, 0)
    }
}

final class AshLogTests: XCTestCase {
    func testAppendsNDJSONEvents() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AshLogTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("ash.jsonl")
        let log = AshLog(url: url)
        log.append(["event": "spark", "session": "4f2a", "duration_ms": 12])
        log.flush()

        XCTAssertEqual(log.count, 1)
        let text = try String(contentsOf: url, encoding: .utf8)
        let object = try NDJSON.decodeLine(text)
        XCTAssertEqual(object["event"]?.stringValue, "spark")
        XCTAssertEqual(object["session"]?.stringValue, "4f2a")
        XCTAssertNotNil(object["ts"]?.stringValue)
    }
}
