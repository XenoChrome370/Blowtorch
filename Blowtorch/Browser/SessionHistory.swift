import Foundation
import os

struct HistoryEntry: Identifiable, Codable, Equatable, Sendable {
    var url: URL
    var title: String
    var host: String
    var visitCount: Int
    var lastVisited: Date
    /// Normalized absolute string. Row identity and search reuse it.
    var urlKey: String

    var id: String { urlKey }

    init(url: URL, title: String, host: String, visitCount: Int, lastVisited: Date, urlKey: String? = nil) {
        self.url = url
        self.title = title
        self.host = host
        self.visitCount = visitCount
        self.lastVisited = lastVisited
        self.urlKey = urlKey ?? url.absoluteString
    }

    private enum CodingKeys: String, CodingKey {
        case url, title, host, visitCount, lastVisited, urlKey
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decode(URL.self, forKey: .url)
        title = try container.decode(String.self, forKey: .title)
        host = try container.decode(String.self, forKey: .host)
        visitCount = try container.decode(Int.self, forKey: .visitCount)
        lastVisited = try container.decode(Date.self, forKey: .lastVisited)
        urlKey = try container.decodeIfPresent(String.self, forKey: .urlKey) ?? url.absoluteString
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        try container.encode(title, forKey: .title)
        try container.encode(host, forKey: .host)
        try container.encode(visitCount, forKey: .visitCount)
        try container.encode(lastVisited, forKey: .lastVisited)
        try container.encode(urlKey, forKey: .urlKey)
    }
}

struct HistoryMatch: Identifiable, Equatable, Sendable {
    var url: URL
    var title: String
    var host: String
    var detail: String

    var id: String { url.absoluteString }
}

/// Local visit log. Private tabs never enter the list.
@MainActor
final class SessionHistory: ObservableObject {
    static let shared = SessionHistory(storageURL: defaultStorageURL)

    nonisolated static let pageCap = 10_000
    nonisolated static let suggestionCap = 6

    @Published private(set) var entries: [HistoryEntry] = []
    @Published private(set) var storageError: String?
    /// Bumps when `entries` changes so the history list can reuse grouped rows.
    private(set) var revision: Int = 0

    private static let logger = Logger(subsystem: "app.blowtorch.browser", category: "history")
    private static let persistDelay: UInt64 = 1_500_000_000
    private let persistenceQueue = DispatchQueue(label: "app.blowtorch.history.persistence", qos: .utility)
    private let persistenceURL: URL
    private var indexByURL: [String: Int] = [:]
    private var persistTask: Task<Void, Never>?
    private var didFinishLoading = false
    private var wasClearedBeforeLoading = false

    /// `storageURL` is injectable so persistence can be exercised without
    /// touching the user's real Application Support folder.
    init(storageURL: URL) {
        persistenceURL = storageURL
        let destination = persistenceURL
        let logger = Self.logger
        persistenceQueue.async { [weak self] in
            var storedEntries: [HistoryEntry] = []
            var loadError: Error?
            do {
                let data = try Data(contentsOf: destination)
                storedEntries = Array(try JSONDecoder().decode([HistoryEntry].self, from: data).prefix(Self.pageCap))
            } catch {
                if (error as NSError).code != NSFileReadNoSuchFileError {
                    loadError = error
                    logger.error("Could not load history: \(error.localizedDescription, privacy: .public)")
                }
            }
            DispatchQueue.main.async {
                self?.finishLoading(storedEntries, error: loadError)
            }
        }
    }

    func record(url: URL, title: String, isPrivate: Bool) {
        guard !isPrivate else { return }
        guard let normalized = Self.normalize(url) else { return }
        let key = normalized.absoluteString
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = normalized.host ?? ""
        let displayTitle = String((trimmed.isEmpty ? host : trimmed).prefix(300))
        var next = entries
        var indicesChanged = true
        if let index = indexByURL[key] {
            var entry = next[index]
            entry.visitCount += 1
            entry.lastVisited = Date()
            if !trimmed.isEmpty {
                entry.title = displayTitle
            }
            entry.urlKey = key
            if index == 0 {
                // Revisiting the most recent entry (reload, or back to the current
                // page). Update it in place instead of removing and re-inserting,
                // which would copy and shift the whole array for no net change.
                next[index] = entry
                indicesChanged = false
            } else {
                next.remove(at: index)
                next.insert(entry, at: 0)
            }
        } else {
            next.insert(
                HistoryEntry(
                    url: normalized,
                    title: displayTitle,
                    host: host,
                    visitCount: 1,
                    lastVisited: Date(),
                    urlKey: key
                ),
                at: 0
            )
            if next.count > Self.pageCap {
                next.removeLast(next.count - Self.pageCap)
            }
        }
        entries = next
        noteEntriesChanged(immediate: false, indicesChanged: indicesChanged)
    }

    func remove(url: URL) {
        guard let normalized = Self.normalize(url) else { return }
        let key = normalized.absoluteString
        guard let index = indexByURL[key] else { return }
        var next = entries
        next.remove(at: index)
        entries = next
        noteEntriesChanged(immediate: false)
    }

    func clear() {
        if !didFinishLoading {
            wasClearedBeforeLoading = true
        }
        entries = []
        indexByURL.removeAll(keepingCapacity: true)
        revision &+= 1
        persistNow()
    }

    func flush() {
        if persistTask != nil {
            persistNow()
        }
        persistenceQueue.sync {}
    }

    func title(for url: URL) -> String? {
        guard let normalized = Self.normalize(url) else { return nil }
        guard let index = indexByURL[normalized.absoluteString] else { return nil }
        return entries[index].title
    }

    nonisolated static func suggestions(
        matching query: String,
        in entries: [HistoryEntry],
        limit: Int = suggestionCap,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) -> [HistoryMatch] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty, limit > 0, !isCancelled() else { return [] }
        var ranked: [(entry: HistoryEntry, score: Int)] = []
        ranked.reserveCapacity(min(limit, entries.count))

        for (offset, entry) in entries.enumerated() {
            if offset.isMultiple(of: 64), isCancelled() { return [] }
            let title = entry.title
            let host = entry.host
            var score = 0
            if let hostMatch = host.range(of: needle, options: .caseInsensitive) {
                score += hostMatch.lowerBound == host.startIndex ? 120 : 70
            }
            if let titleMatch = title.range(of: needle, options: .caseInsensitive) {
                score += titleMatch.lowerBound == title.startIndex ? 90 : 50
            }
            let path = entry.url.path
            if path.range(of: needle, options: .caseInsensitive) != nil {
                score += 30
            } else if entry.urlKey.range(of: needle, options: .caseInsensitive) != nil {
                score += 20
            }
            guard score > 0 else { continue }
            score += min(entry.visitCount, 20)

            let insertionIndex = ranked.firstIndex { current in
                score > current.score
                    || (score == current.score && entry.lastVisited > current.entry.lastVisited)
            } ?? ranked.endIndex
            guard insertionIndex < limit else { continue }
            ranked.insert((entry, score), at: insertionIndex)
            if ranked.count > limit {
                ranked.removeLast()
            }
        }

        return ranked.map { entry, _ in
            HistoryMatch(
                url: entry.url,
                title: entry.title,
                host: entry.host,
                detail: Self.detail(for: entry.url)
            )
        }
    }

    /// http(s) only. Strips fragments, credentials, and common click-tracking parameters.
    static func normalize(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let scheme = components.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else { return nil }
        components.user = nil
        components.password = nil
        guard let host = components.host?.lowercased(), !host.isEmpty else { return nil }
        components.scheme = scheme
        components.host = host
        components.fragment = nil
        if components.path.isEmpty || components.path == "/" {
            components.path = ""
        }
        if let items = components.queryItems, !items.isEmpty {
            let kept = items.filter { !isTrackingParameter($0.name) }
            components.queryItems = kept.isEmpty ? nil : kept
        }
        guard let normalized = components.url else { return nil }
        if normalized.absoluteString.count > 2048 { return nil }
        return normalized
    }

    private static func isTrackingParameter(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower.hasPrefix("utm_") { return true }
        switch lower {
        case "fbclid", "gclid", "gbraid", "wbraid", "dclid", "msclkid",
             "mc_cid", "mc_eid", "igshid", "yclid", "_ga", "twclid",
             "ttclid", "li_fat_id", "scid", "epik", "srsltid", "vero_id":
            return true
        default:
            return false
        }
    }

    nonisolated private static func detail(for url: URL) -> String {
        let host = url.host ?? ""
        var path = url.path
        if path == "/" { path = "" }
        if let query = url.query, !query.isEmpty {
            path += "?\(query)"
        }
        if path.isEmpty { return host }
        return host + path
    }

    private func noteEntriesChanged(immediate: Bool, indicesChanged: Bool = true) {
        if indicesChanged {
            rebuildIndex()
        }
        revision &+= 1
        if immediate {
            persistNow()
        } else {
            persistSoon()
        }
    }

    private func rebuildIndex() {
        indexByURL.removeAll(keepingCapacity: true)
        for (index, entry) in entries.enumerated() {
            indexByURL[entry.urlKey] = index
        }
    }

    private func persistSoon() {
        persistTask?.cancel()
        persistTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.persistDelay)
            guard !Task.isCancelled else { return }
            self.persistTask = nil
            self.writeSnapshot()
        }
    }

    private func persistNow() {
        persistTask?.cancel()
        persistTask = nil
        writeSnapshot()
    }

    private func writeSnapshot() {
        let snapshot = entries
        let destination = persistenceURL
        let logger = Self.logger
        persistenceQueue.async { [weak self] in
            do {
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: destination, options: .atomic)
                DispatchQueue.main.async {
                    self?.storageError = nil
                }
            } catch {
                logger.error("Could not save history: \(error.localizedDescription, privacy: .public)")
                DispatchQueue.main.async {
                    self?.storageError = "History could not be saved."
                }
            }
        }
    }

    private func finishLoading(_ storedEntries: [HistoryEntry], error: Error?) {
        didFinishLoading = true
        storageError = error == nil ? nil : "History could not be loaded."
        if !wasClearedBeforeLoading {
            merge(storedEntries)
        }
        if wasClearedBeforeLoading || !entries.isEmpty {
            noteEntriesChanged(immediate: true)
        } else {
            rebuildIndex()
        }
    }

    private func merge(_ storedEntries: [HistoryEntry]) {
        var merged = Array(storedEntries.prefix(Self.pageCap))
        var mergedIndex: [String: Int] = [:]
        mergedIndex.reserveCapacity(merged.count)
        for (index, entry) in merged.enumerated() {
            mergedIndex[entry.urlKey] = index
        }
        for local in entries.reversed() {
            if let index = mergedIndex[local.urlKey] {
                var previous = merged.remove(at: index)
                previous.visitCount += local.visitCount
                previous.title = local.title
                previous.lastVisited = local.lastVisited
                previous.urlKey = local.urlKey
                merged.insert(previous, at: 0)
                mergedIndex.removeAll(keepingCapacity: true)
                for (position, entry) in merged.enumerated() {
                    mergedIndex[entry.urlKey] = position
                }
            } else {
                merged.insert(local, at: 0)
                mergedIndex.removeAll(keepingCapacity: true)
                for (position, entry) in merged.enumerated() {
                    mergedIndex[entry.urlKey] = position
                }
            }
        }
        entries = Array(merged.prefix(Self.pageCap))
    }

    private static var applicationSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Blowtorch", isDirectory: true)
    }

    private static var defaultStorageURL: URL {
        applicationSupportDirectory
            .appendingPathComponent("Browser", isDirectory: true)
            .appendingPathComponent("history.json")
    }
}
