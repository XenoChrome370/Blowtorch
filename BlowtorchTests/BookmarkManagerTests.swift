import XCTest
@testable import Blowtorch

@MainActor
final class BookmarkManagerTests: XCTestCase {
    func testToggleAddsAndRemoves() {
        let manager = BookmarkManager(storageURL: temporaryFile("bookmarks.json"))
        let url = URL(string: "https://example.com/page")!

        XCTAssertTrue(manager.toggle(url: url, title: "Example"))
        XCTAssertTrue(manager.contains(url))
        XCTAssertEqual(manager.bookmarks.count, 1)

        XCTAssertFalse(manager.toggle(url: url, title: "Example"))
        XCTAssertFalse(manager.contains(url))
        XCTAssertTrue(manager.bookmarks.isEmpty)
    }

    func testDuplicateAddIsIgnored() {
        let manager = BookmarkManager(storageURL: temporaryFile("bookmarks.json"))
        let url = URL(string: "https://example.com/dupe")!
        manager.add(url: url, title: "First")
        manager.add(url: url, title: "Second")
        XCTAssertEqual(manager.bookmarks.count, 1)
        XCTAssertEqual(manager.bookmarks.first?.title, "First")
    }

    func testNormalizationIgnoresFragmentAndHostCase() {
        let manager = BookmarkManager(storageURL: temporaryFile("bookmarks.json"))
        manager.add(url: URL(string: "https://EXAMPLE.com/a#one")!, title: "A")
        XCTAssertTrue(manager.contains(URL(string: "https://example.com/a#two")!))
        XCTAssertEqual(manager.bookmarks.first?.url.absoluteString, "https://example.com/a")
    }

    func testTitleFallsBackToHost() {
        let manager = BookmarkManager(storageURL: temporaryFile("bookmarks.json"))
        manager.add(url: URL(string: "https://example.com/")!, title: "   ")
        XCTAssertEqual(manager.bookmarks.first?.title, "example.com")
    }

    func testRemoveDropsBookmark() {
        let manager = BookmarkManager(storageURL: temporaryFile("bookmarks.json"))
        let url = URL(string: "https://example.com/remove")!
        manager.add(url: url, title: "Remove")
        manager.remove(url: url)
        XCTAssertTrue(manager.bookmarks.isEmpty)
        XCTAssertFalse(manager.contains(url))
    }

    func testPersistenceRoundTrip() throws {
        let file = temporaryFile("bookmarks.json")
        let writer = BookmarkManager(storageURL: file)
        writer.add(url: URL(string: "https://example.com/kept")!, title: "Kept")
        writer.flush()

        let reader = BookmarkManager(storageURL: file)
        XCTAssertEqual(reader.bookmarks.map(\.title), ["Kept"])
        XCTAssertTrue(reader.contains(URL(string: "https://example.com/kept")!))
    }

    func testCorruptFileSurfacesStorageError() throws {
        let file = temporaryFile("bookmarks.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: file)

        let manager = BookmarkManager(storageURL: file)
        XCTAssertTrue(manager.bookmarks.isEmpty)
        XCTAssertNotNil(manager.storageError)
    }

    private func temporaryFile(_ name: String) -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory.appendingPathComponent(name)
    }
}
