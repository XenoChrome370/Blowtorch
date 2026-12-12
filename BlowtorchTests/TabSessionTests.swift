import XCTest
@testable import Blowtorch

final class TabSessionTests: XCTestCase {
    func testCaptureDropsPrivateTabsAndRemapsSelection() {
        let inputs = [
            input(url: "https://one.example/", title: "One"),
            input(url: "https://private.example/", title: "Private", isPrivate: true),
            input(url: "https://two.example/", title: "Two"),
        ]

        let window = TabSessionWindow(
            inputs: inputs,
            activeIndex: 2,
            splitLeftIndex: 0,
            splitRightIndex: 1,
            splitRatio: 0.5
        )

        XCTAssertEqual(window?.tabs.map(\.title), ["One", "Two"])
        XCTAssertEqual(window?.tabs.map { $0.url?.absoluteString }, ["https://one.example/", "https://two.example/"])
        XCTAssertEqual(window?.activeIndex, 1)
        // The right split pane was private, so the split is dropped.
        XCTAssertNil(window?.splitLeftIndex)
        XCTAssertNil(window?.splitRightIndex)
        XCTAssertFalse(window?.isSplitViewEnabled ?? true)
    }

    func testCaptureClampsSplitRatio() {
        let inputs = [input(url: "https://one.example/", title: "One")]
        let low = TabSessionWindow(inputs: inputs, activeIndex: 0, splitLeftIndex: nil, splitRightIndex: nil, splitRatio: 0.01)
        let high = TabSessionWindow(inputs: inputs, activeIndex: 0, splitLeftIndex: nil, splitRightIndex: nil, splitRatio: 9)
        XCTAssertEqual(low?.splitRatio, TabSessionWindow.ratioRange.lowerBound)
        XCTAssertEqual(high?.splitRatio, TabSessionWindow.ratioRange.upperBound)
    }

    func testCaptureDropsBlankWindowButKeepsBlankTabBesideRealOnes() {
        let blankOnly = [input(url: nil, title: "New Tab")]
        XCTAssertNil(TabSessionWindow(inputs: blankOnly, activeIndex: 0, splitLeftIndex: nil, splitRightIndex: nil, splitRatio: 0.5))

        let mixed = [
            input(url: "https://one.example/", title: "One"),
            input(url: nil, title: "New Tab"),
        ]
        let window = TabSessionWindow(inputs: mixed, activeIndex: 1, splitLeftIndex: nil, splitRightIndex: nil, splitRatio: 0.5)
        XCTAssertEqual(window?.tabs.count, 2)
        XCTAssertNil(window?.tabs[1].url)
        XCTAssertEqual(window?.activeIndex, 1)
    }

    func testCaptureKeepsInternalPagesWithoutURL() {
        let inputs = [
            TabSessionTabInput(url: nil, title: "History", page: .history, isPrivate: false),
        ]
        let window = TabSessionWindow(inputs: inputs, activeIndex: 0, splitLeftIndex: nil, splitRightIndex: nil, splitRatio: 0.5)
        XCTAssertEqual(window?.tabs.first?.page, .history)
        XCTAssertNil(window?.tabs.first?.url)
    }

    func testCaptureRejectsNonWebSchemesAndEmptyTitlesFallBack() {
        let inputs = [
            input(url: "file:///tmp/start.html", title: ""),
            input(url: "https://one.example/", title: "One"),
        ]
        let window = TabSessionWindow(inputs: inputs, activeIndex: 0, splitLeftIndex: nil, splitRightIndex: nil, splitRatio: 0.5)
        XCTAssertNil(window?.tabs.first?.url)
        XCTAssertEqual(window?.tabs.first?.title, "New Tab")
    }

    func testSnapshotFileRoundTrip() throws {
        let file = temporaryFile("session.json")
        let snapshot = TabSessionSnapshot(windows: [
            TabSessionWindow(
                tabs: [
                    TabSessionTab(url: URL(string: "https://one.example/"), title: "One", page: .web),
                    TabSessionTab(url: nil, title: "New Tab", page: .web),
                ],
                activeIndex: 0,
                splitLeftIndex: 0,
                splitRightIndex: 1,
                splitRatio: 0.4
            )
        ])

        try TabSessionFile(url: file).save(snapshot)
        let loaded = TabSessionFile(url: file).load()
        XCTAssertEqual(loaded, snapshot)
    }

    func testFileIgnoresNewerVersions() throws {
        let file = temporaryFile("session.json")
        let future = TabSessionSnapshot(version: TabSessionSnapshot.currentVersion + 1, windows: [])
        try TabSessionFile(url: file).save(future)
        XCTAssertNil(TabSessionFile(url: file).load())
    }

    func testCorruptFileIsIgnored() throws {
        let file = temporaryFile("session.json")
        try Data("nope".utf8).write(to: file)
        XCTAssertNil(TabSessionFile(url: file).load())
    }

    private func input(url: String?, title: String, isPrivate: Bool = false) -> TabSessionTabInput {
        TabSessionTabInput(
            url: url.flatMap(URL.init(string:)),
            title: title,
            page: .web,
            isPrivate: isPrivate
        )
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

@MainActor
final class TabSessionStoreTests: XCTestCase {
    func testDisablingUnloadLeavesRestoredBackgroundPagesDormant() async throws {
        let file = temporaryFile("session.json")
        let background = (0..<24).map {
            TabSessionTab(url: URL(string: "https://example.invalid/\($0)"), title: "Page \($0)", page: .web)
        }
        // Native library panes make it possible to test a real restored strip
        // without creating even one WKWebView or issuing any page requests.
        let original = TabSessionWindow(
            tabs: [.init(url: nil, title: "History", page: .history),
                   .init(url: nil, title: "Bookmarks", page: .bookmarks)] + background,
            activeIndex: 1, splitLeftIndex: 0, splitRightIndex: 1, splitRatio: 0.4
        )
        try TabSessionFile(url: file).save(TabSessionSnapshot(windows: [original]))
        let prefs = BrowserPreferences.shared
        let previous = prefs.lazyLoadBackgroundTabs
        defer { prefs.lazyLoadBackgroundTabs = previous }
        prefs.lazyLoadBackgroundTabs = true
        let manager = TabManager(contentRules: .shared, sessionStore: TabSessionStore(storageURL: file))
        prefs.lazyLoadBackgroundTabs = false
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(manager.sessionWindow(), original)
        for tab in manager.tabs.dropFirst(2) {
            XCTAssertTrue(tab.isSuspended)
            XCTAssertNil(manager.loadState(for: tab.id))
        }
    }

    func testClaimKeepsWindowOrderAndFlushPreservesUnclaimedWindows() throws {
        let file = temporaryFile("session.json")
        let first = window(title: "First", url: "https://one.example/")
        let second = window(title: "Second", url: "https://two.example/")
        try TabSessionFile(url: file).save(TabSessionSnapshot(windows: [first, second]))

        let store = TabSessionStore(storageURL: file)
        XCTAssertEqual(store.claimWindowSnapshot(), first)
        store.flush()

        XCTAssertEqual(TabSessionFile(url: file).load()?.windows, [second])
    }

    func testFlushBeforeClaimKeepsEveryWindow() throws {
        let file = temporaryFile("session.json")
        let windows = [
            window(title: "First", url: "https://one.example/"),
            window(title: "Second", url: "https://two.example/"),
        ]
        try TabSessionFile(url: file).save(TabSessionSnapshot(windows: windows))

        let store = TabSessionStore(storageURL: file)
        store.flush()

        XCTAssertEqual(TabSessionFile(url: file).load()?.windows, windows)
    }

    func testStartRestoredWindowsRequestsTheRemainingWindows() async {
        let file = temporaryFile("session.json")
        let windows = [
            window(title: "First", url: "https://one.example/"),
            window(title: "Second", url: "https://two.example/"),
            window(title: "Third", url: "https://three.example/"),
        ]
        try? TabSessionFile(url: file).save(TabSessionSnapshot(windows: windows))

        let store = TabSessionStore(storageURL: file)
        _ = store.claimWindowSnapshot()

        let opened = expectation(description: "remaining windows opened")
        opened.expectedFulfillmentCount = 2
        store.startRestoredWindowsIfNeeded {
            opened.fulfill()
        }
        await fulfillment(of: [opened], timeout: 2)
    }

    private func window(title: String, url: String) -> TabSessionWindow {
        TabSessionWindow(
            tabs: [TabSessionTab(url: URL(string: url), title: title, page: .web)],
            activeIndex: 0,
            splitLeftIndex: nil,
            splitRightIndex: nil,
            splitRatio: 0.5
        )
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
