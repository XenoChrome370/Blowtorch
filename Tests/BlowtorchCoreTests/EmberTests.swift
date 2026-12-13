import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

final class EmberStoreTests: XCTestCase {
    private func makeStore(maxBytes: Int = 32 * 1024 * 1024, maxCount: Int = 128) -> (EmberStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmberStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = EmberStore(directory: root, maxBytes: maxBytes, maxCount: maxCount)
        return (store, root)
    }

    private func document(_ text: String) -> BeamDocument {
        BeamDocument.assemble(
            [
                RawNode(key: "k0", role: "heading", text: text, name: text, level: 1),
                RawNode(key: "k1", role: "paragraph", text: text, name: text),
            ],
            html: "<h1>\(text)</h1>"
        )
    }

    func testStoreLookupListAndDrop() throws {
        let (store, _) = makeStore()
        let doc = document("Alpha")
        store.store(doc, url: "https://example.com/")

        let entry = try XCTUnwrap(store.entry(forURL: "https://example.com/"))
        XCTAssertEqual(entry.url, "https://example.com/")
        XCTAssertEqual(entry.contentHash, doc.contentHash)
        XCTAssertEqual(entry.blocks.map(\.id), ["b1", "b2"])
        XCTAssertEqual(entry.document.html, doc.html)

        let summaries = store.list()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries.first?.url, "https://example.com/")
        XCTAssertGreaterThan(summaries.first?.bytes ?? 0, 0)

        XCTAssertTrue(store.drop(url: "https://example.com/"))
        XCTAssertNil(store.entry(forURL: "https://example.com/"))
        XCTAssertFalse(store.drop(url: "https://example.com/"))
    }

    func testEvictsOldestByCount() throws {
        let (store, _) = makeStore(maxBytes: .max, maxCount: 2)
        for index in 0..<3 {
            store.store(document("Page \(index)"), url: "https://example.com/\(index)")
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(store.count, 2)
        XCTAssertNil(store.entry(forURL: "https://example.com/0"))
        XCTAssertNotNil(store.entry(forURL: "https://example.com/1"))
        XCTAssertNotNil(store.entry(forURL: "https://example.com/2"))
    }

    func testEvictsToStayUnderByteCeiling() throws {
        let (store, _) = makeStore(maxBytes: 2_000, maxCount: 128)
        for index in 0..<10 {
            store.store(document(String(repeating: "x", count: 400) + "\(index)"), url: "https://example.com/\(index)")
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertLessThanOrEqual(store.totalBytes, 2_000)
        XCTAssertLessThanOrEqual(store.count, 10)
    }

    func testDropAllReportsCount() {
        let (store, _) = makeStore()
        store.store(document("A"), url: "https://a.example/")
        store.store(document("B"), url: "https://b.example/")
        XCTAssertEqual(store.dropAll(), 2)
        XCTAssertEqual(store.count, 0)
    }
}
