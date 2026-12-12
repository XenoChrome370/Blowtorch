import Foundation
import os

/// Which kind of page a restored tab shows. Internal library pages are metadata
/// only, so they can be restored without a `WKWebView`.
enum TabSessionPage: String, Codable, Equatable, Sendable {
    case web
    case history
    case downloads
    case bookmarks
}

struct TabSessionTab: Codable, Equatable, Sendable {
    var url: URL?
    var title: String
    var page: TabSessionPage
}

/// One window's tabs, order, selection, and split panes.
struct TabSessionWindow: Codable, Equatable, Sendable {
    var tabs: [TabSessionTab]
    var activeIndex: Int?
    var splitLeftIndex: Int?
    var splitRightIndex: Int?
    var splitRatio: Double

    var isSplitViewEnabled: Bool {
        guard let left = splitLeftIndex, let right = splitRightIndex else { return false }
        return left != right && tabs.indices.contains(left) && tabs.indices.contains(right)
    }

    private enum CodingKeys: String, CodingKey {
        case tabs, activeIndex, splitLeftIndex, splitRightIndex, splitRatio
    }

    init(
        tabs: [TabSessionTab],
        activeIndex: Int?,
        splitLeftIndex: Int?,
        splitRightIndex: Int?,
        splitRatio: Double
    ) {
        self.tabs = tabs
        self.activeIndex = activeIndex
        self.splitLeftIndex = splitLeftIndex
        self.splitRightIndex = splitRightIndex
        self.splitRatio = splitRatio
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tabs = try container.decode([TabSessionTab].self, forKey: .tabs)
        activeIndex = try container.decodeIfPresent(Int.self, forKey: .activeIndex)
        splitLeftIndex = try container.decodeIfPresent(Int.self, forKey: .splitLeftIndex)
        splitRightIndex = try container.decodeIfPresent(Int.self, forKey: .splitRightIndex)
        splitRatio = try container.decodeIfPresent(Double.self, forKey: .splitRatio) ?? 0.5
    }
}

/// Raw tab state handed to the snapshot builder. Kept separate from `BrowserTab`
/// so the capture rules can be tested without WebKit.
struct TabSessionTabInput {
    var url: URL?
    var title: String
    var page: TabSessionPage
    var isPrivate: Bool
}

extension TabSessionWindow {
    static let ratioRange: ClosedRange<Double> = 0.28...0.72
    private static let titleCap = 300

    /// Builds a restorable window. Private tabs are dropped, selection and split
    /// indices are remapped to the kept tabs, and an all-blank window is discarded.
    init?(
        inputs: [TabSessionTabInput],
        activeIndex: Int?,
        splitLeftIndex: Int?,
        splitRightIndex: Int?,
        splitRatio: Double
    ) {
        var kept: [TabSessionTab] = []
        var indexMap: [Int: Int] = [:]
        kept.reserveCapacity(inputs.count)
        for (index, input) in inputs.enumerated() {
            guard !input.isPrivate else { continue }
            indexMap[index] = kept.count
            kept.append(
                TabSessionTab(
                    url: Self.persistedURL(input.url),
                    title: Self.displayTitle(input.title, url: input.url),
                    page: input.page
                )
            )
        }
        guard !kept.isEmpty else { return nil }
        // A window that only holds a fresh start page has nothing worth restoring.
        guard kept.contains(where: { $0.url != nil || $0.page != .web }) else { return nil }

        let mappedActive = activeIndex.flatMap { indexMap[$0] } ?? 0
        var mappedLeft = splitLeftIndex.flatMap { indexMap[$0] }
        var mappedRight = splitRightIndex.flatMap { indexMap[$0] }
        // A split needs both panes; dropping one side invalidates the pair.
        if mappedLeft == nil || mappedRight == nil || mappedLeft == mappedRight {
            mappedLeft = nil
            mappedRight = nil
        }

        self.init(
            tabs: kept,
            activeIndex: kept.indices.contains(mappedActive) ? mappedActive : 0,
            splitLeftIndex: mappedLeft,
            splitRightIndex: mappedRight,
            splitRatio: min(Self.ratioRange.upperBound, max(Self.ratioRange.lowerBound, splitRatio))
        )
    }

    /// Only web URLs survive a relaunch. File URLs (the start page), `about:`
    /// documents, and custom schemes are session artifacts, not addresses.
    private static func persistedURL(_ url: URL?) -> URL? {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty
        else { return nil }
        return url
    }

    private static func displayTitle(_ raw: String, url: URL?) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return String(trimmed.prefix(titleCap))
        }
        if let host = url?.host, !host.isEmpty {
            return host
        }
        return "New Tab"
    }
}

struct TabSessionSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version: Int
    var windows: [TabSessionWindow]

    private enum CodingKeys: String, CodingKey {
        case version, windows
    }

    init(version: Int = currentVersion, windows: [TabSessionWindow]) {
        self.version = version
        self.windows = windows
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 0
        windows = try container.decodeIfPresent([TabSessionWindow].self, forKey: .windows) ?? []
    }
}

/// Reads and writes the session document.
struct TabSessionFile: Sendable {
    let url: URL

    func load() -> TabSessionSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let snapshot = try? JSONDecoder().decode(TabSessionSnapshot.self, from: data) else { return nil }
        // A document from a newer build is left untouched rather than guessed at.
        guard snapshot.version <= TabSessionSnapshot.currentVersion else { return nil }
        return snapshot
    }

    func save(_ snapshot: TabSessionSnapshot) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: url, options: .atomic)
    }
}

/// Process-wide session persistence. Restoring reads tab metadata only; each
/// page's `WKWebView` is created later, when the tab is actually selected.
@MainActor
final class TabSessionStore {
    static let shared = TabSessionStore(storageURL: defaultStorageURL)

    private nonisolated static let logger = Logger(subsystem: "app.blowtorch.browser", category: "session")
    private static let saveDelay: UInt64 = 700_000_000

    private struct WeakManager {
        weak var manager: TabManager?
    }

    private let file: TabSessionFile
    private let persistenceQueue = DispatchQueue(label: "app.blowtorch.session.persistence", qos: .utility)
    private var managers: [WeakManager] = []
    /// Windows from the previous launch that no live window has claimed yet.
    private var pending: [TabSessionWindow]
    private var saveTask: Task<Void, Never>?
    /// Don't overwrite the file until the launch windows have claimed their tabs.
    private var isRestoring: Bool
    private var didStartRestore = false

    init(storageURL: URL) {
        file = TabSessionFile(url: storageURL)
        let loaded = file.load()?.windows ?? []
        pending = loaded
        isRestoring = !loaded.isEmpty
    }

    // MARK: - Restore

    /// Called once per browser window while it is being created.
    func claimWindowSnapshot() -> TabSessionWindow? {
        guard !pending.isEmpty else { return nil }
        return pending.removeFirst()
    }

    /// Opens the windows saved for the previous session. The first window is
    /// created by SwiftUI; any remaining ones are requested after it appears.
    func startRestoredWindowsIfNeeded(open: @escaping () -> Void) {
        guard !didStartRestore else { return }
        didStartRestore = true
        let remaining = pending.count
        guard remaining > 0 else {
            isRestoring = false
            return
        }
        Task { @MainActor in
            // One per turn so SwiftUI creates a distinct window for each request.
            for _ in 0..<remaining {
                open()
                await Task.yield()
            }
            self.isRestoring = false
            self.scheduleSave()
        }
    }

    // MARK: - Save

    func register(_ manager: TabManager) {
        managers.removeAll { $0.manager == nil }
        if managers.contains(where: { $0.manager === manager }) { return }
        managers.append(WeakManager(manager: manager))
    }

    /// A closed window no longer contributes; its snapshot is pruned on the next write.
    func noteManagerClosed() {
        scheduleSave()
    }

    func scheduleSave() {
        guard !isRestoring else { return }
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.saveDelay)
            guard !Task.isCancelled, let self else { return }
            self.saveTask = nil
            let snapshot = self.buildSnapshot()
            self.persistenceQueue.async { [file = self.file] in
                do {
                    try file.save(snapshot)
                } catch {
                    Self.logger.error("Could not save session: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    /// Writes synchronously so closing the app does not lose the last tab change.
    func flush() {
        saveTask?.cancel()
        saveTask = nil
        let snapshot = buildSnapshot()
        persistenceQueue.sync { [file = self.file] in
            do {
                try file.save(snapshot)
            } catch {
                Self.logger.error("Could not save session: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func buildSnapshot() -> TabSessionSnapshot {
        managers.removeAll { $0.manager == nil }
        var windows = managers.compactMap { $0.manager?.sessionWindow() }
        // Windows that were not claimed this launch stay in the document.
        windows.append(contentsOf: pending)
        return TabSessionSnapshot(windows: windows)
    }

    private static var applicationSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Blowtorch", isDirectory: true)
    }

    private static var defaultStorageURL: URL {
        applicationSupportDirectory
            .appendingPathComponent("Browser", isDirectory: true)
            .appendingPathComponent("session.json")
    }
}
