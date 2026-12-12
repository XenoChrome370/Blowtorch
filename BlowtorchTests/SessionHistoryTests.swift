import XCTest
@testable import Blowtorch

@MainActor
final class SessionHistoryTests: XCTestCase {
    func testNormalizeStripsFragmentCredentialsAndTracking() {
        let raw = URL(string: "HTTPS://user:pass@Example.COM/Path/?utm_source=x&id=7&fbclid=y#section")!
        let normalized = SessionHistory.normalize(raw)
        XCTAssertEqual(normalized?.absoluteString, "https://example.com/Path/?id=7")
    }

    func testNormalizeDropsRootPathAndRejectsNonWebSchemes() {
        XCTAssertEqual(
            SessionHistory.normalize(URL(string: "https://example.com/")!)?.absoluteString,
            "https://example.com"
        )
        XCTAssertNil(SessionHistory.normalize(URL(string: "mailto:someone@example.com")!))
        XCTAssertNil(SessionHistory.normalize(URL(string: "about:blank")!))
        XCTAssertNil(SessionHistory.normalize(URL(string: "https://")!))
    }

    func testRecordDeduplicatesAndReordersMostRecentFirst() {
        let history = SessionHistory(storageURL: temporaryFile("history.json"))
        let first = URL(string: "https://example.com/a")!
        let second = URL(string: "https://example.com/b")!

        history.record(url: first, title: "First", isPrivate: false)
        history.record(url: second, title: "Second", isPrivate: false)
        history.record(url: first, title: "First again", isPrivate: false)

        XCTAssertEqual(history.entries.map(\.urlKey), [first.absoluteString, second.absoluteString])
        XCTAssertEqual(history.entries.first?.visitCount, 2)
        XCTAssertEqual(history.entries.first?.title, "First again")
    }

    func testPrivateVisitsAreIgnored() {
        let history = SessionHistory(storageURL: temporaryFile("history.json"))
        history.record(url: URL(string: "https://private.example.com")!, title: "Private", isPrivate: true)
        XCTAssertTrue(history.entries.isEmpty)
    }

    func testRemoveDropsTheEntry() {
        let history = SessionHistory(storageURL: temporaryFile("history.json"))
        let url = URL(string: "https://example.com/remove")!
        history.record(url: url, title: "Remove", isPrivate: false)
        history.remove(url: url)
        XCTAssertTrue(history.entries.isEmpty)
    }

    func testFlushWritesJSONSnapshot() throws {
        let file = temporaryFile("history.json")
        let history = SessionHistory(storageURL: file)
        let url = URL(string: "https://example.com/persisted")!
        history.record(url: url, title: "Persisted", isPrivate: false)
        history.flush()

        let data = try Data(contentsOf: file)
        let entries = try JSONDecoder().decode([HistoryEntry].self, from: data)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.urlKey, "https://example.com/persisted")
    }

    func testSuggestionsRankHostPrefixAboveLaterMatches() {
        let now = Date()
        let entries = [
            HistoryEntry(url: URL(string: "https://notexample.com/x")!, title: "Other", host: "notexample.com", visitCount: 50, lastVisited: now),
            HistoryEntry(url: URL(string: "https://example.com/a")!, title: "Example", host: "example.com", visitCount: 1, lastVisited: now.addingTimeInterval(-60)),
        ]

        let matches = SessionHistory.suggestions(matching: "example", in: entries, limit: 6)
        XCTAssertEqual(matches.first?.host, "example.com")
        XCTAssertEqual(matches.count, 2)
    }

    func testSuggestionsRespectLimitAndEmptyQuery() {
        let now = Date()
        let entries = (0..<10).map { index in
            HistoryEntry(
                url: URL(string: "https://example.com/\(index)")!,
                title: "Example \(index)",
                host: "example.com",
                visitCount: index,
                lastVisited: now
            )
        }
        XCTAssertEqual(SessionHistory.suggestions(matching: "example", in: entries, limit: 3).count, 3)
        XCTAssertTrue(SessionHistory.suggestions(matching: "   ", in: entries).isEmpty)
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
