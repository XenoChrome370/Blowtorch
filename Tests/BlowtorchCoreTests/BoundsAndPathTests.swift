import BlowtorchCore
import BlowtorchProtocol
import XCTest
@testable import BlowtorchCore

/// Regressions for unbounded wire values: a maximum-size window must never
/// overflow `start + limit`, and untrusted nozzle names must not escape the
/// nozzle directory.
final class BoundsAndPathTests: XCTestCase {
    func testHugeBeamWindowsDoNotOverflow() throws {
        let blocks = (1...3).map { index in
            BeamBlock(
                id: "b\(index)",
                key: "k\(index)",
                role: "paragraph",
                text: "text \(index)",
                name: ""
            )
        }
        let document = BeamDocument(blocks: blocks, contentHash: "hash")

        let window = try document.window(cursor: "b1", maxBlocks: Int.max)
        XCTAssertEqual(window.blocks.map(\.id), ["b2", "b3"])
        XCTAssertFalse(window.truncated)

        let found = try document.find(query: "text", regex: false, cursor: "b1", maxMatches: Int.max)
        XCTAssertEqual(found.matches.map(\.id), ["b2", "b3"])
    }

    func testEmptyAndNegativeWindowsStayBounded() throws {
        let document = BeamDocument(
            blocks: [
                BeamBlock(id: "b1", key: "k1", role: "paragraph", text: "one", name: ""),
                BeamBlock(id: "b2", key: "k2", role: "paragraph", text: "two", name: ""),
            ],
            contentHash: "hash"
        )
        let window = try document.window(cursor: nil, maxBlocks: Int.min)
        XCTAssertEqual(window.blocks.map(\.id), ["b1"])
    }

    func testNozzleStoreRejectsTraversalNames() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchNozzleBounds-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = BlowtorchPaths(root: root)
        try paths.createDirectories()
        let store = NozzleStore(paths: paths)

        // A valid identity just outside nozzles/ must be unreachable by name.
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let identity = NozzleIdentity(name: "outside", userAgent: "secret", identifier: UUID().uuidString)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(identity).write(to: outside.appendingPathComponent("nozzle.json"))

        XCTAssertNil(store.load("../outside"))
        XCTAssertNil(store.load(".."))
        XCTAssertNil(store.load("outside/../outside"))
        XCTAssertFalse(store.exists("../outside"))
    }

    func testNozzleIdentifierIsRepairedOnSave() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchNozzleId-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = BlowtorchPaths(root: root)
        try paths.createDirectories()
        let store = NozzleStore(paths: paths)

        try store.save(NozzleIdentity(name: "bad-id", identifier: "not-a-uuid"))
        let loaded = try XCTUnwrap(store.load("bad-id"))
        XCTAssertNotNil(UUID(uuidString: loaded.identifier))
    }

    func testStreamedFileHashMatchesDataHash() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BlowtorchHash-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let data = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) })
        let file = root.appendingPathComponent("blob.bin")
        try data.write(to: file)

        XCTAssertEqual(ContentHash.hex(fileAt: file), ContentHash.hex(data))
    }
}
