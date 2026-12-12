import XCTest
@testable import Blowtorch

@MainActor
final class DownloadManagerTests: XCTestCase {
    func testProgressHandlesUnknownAndKnownSizes() {
        var item = makeDownload(status: .inProgress, received: 25, expected: 100)
        XCTAssertEqual(item.progress, 0.25)

        item.expectedBytes = 0
        XCTAssertNil(item.progress)

        item.expectedBytes = 50
        item.receivedBytes = 75
        XCTAssertEqual(item.progress, 1)
    }

    func testInProgressMetadataBecomesInterruptedOnLoad() throws {
        let directory = temporaryDirectory()
        let file = directory.appendingPathComponent("downloads.json")
        let stale = makeDownload(status: .inProgress, received: 10, expected: 100)
        try JSONEncoder().encode([stale]).write(to: file)

        let manager = DownloadManager(metadataURL: file, downloadDirectory: directory)
        XCTAssertEqual(manager.downloads.count, 1)
        XCTAssertEqual(manager.downloads.first?.status, .interrupted)
        XCTAssertEqual(manager.downloads.first?.errorMessage, "The app closed before this download finished.")
    }

    func testPrivateDownloadsAreNotPersisted() {
        let active = makeDownload(status: .completed, received: 1, expected: 1)
        var privateItem = makeDownload(status: .completed, received: 1, expected: 1)
        privateItem.isPrivate = true

        let persisted = DownloadManager.persistedItems([active, privateItem])
        XCTAssertEqual(persisted.map(\.id), [active.id])
    }

    func testClearFinishedDropsInterruptedItems() throws {
        let directory = temporaryDirectory()
        let file = directory.appendingPathComponent("downloads.json")
        try JSONEncoder().encode([makeDownload(status: .inProgress, received: 10, expected: 100)]).write(to: file)

        let manager = DownloadManager(metadataURL: file, downloadDirectory: directory)
        XCTAssertEqual(manager.downloads.first?.status, .interrupted)

        manager.clearFinished()
        manager.flush()
        XCTAssertTrue(manager.downloads.isEmpty)
    }

    func testRemoveFromListAndFlushRoundTrip() throws {
        let directory = temporaryDirectory()
        let file = directory.appendingPathComponent("downloads.json")
        let item = makeDownload(status: .completed, received: 100, expected: 100)
        try JSONEncoder().encode([item]).write(to: file)

        let reloaded = DownloadManager(metadataURL: file, downloadDirectory: directory)
        XCTAssertEqual(reloaded.downloads.count, 1)

        reloaded.removeFromList(item.id)
        reloaded.flush()

        let data = try Data(contentsOf: file)
        XCTAssertTrue(try JSONDecoder().decode([BrowserDownload].self, from: data).isEmpty)
    }

    private func makeDownload(status: DownloadStatus, received: Int64, expected: Int64) -> BrowserDownload {
        BrowserDownload(
            id: UUID(),
            filename: "file.zip",
            sourceURL: "https://example.com/file.zip",
            destinationPath: nil,
            status: status,
            startedAt: Date(timeIntervalSince1970: 0),
            receivedBytes: received,
            expectedBytes: expected,
            errorMessage: nil,
            isPrivate: false
        )
    }

    private func temporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }
}
