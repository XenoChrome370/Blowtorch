import Foundation
import os

struct Bookmark: Identifiable, Codable, Equatable {
    var id: UUID
    var url: URL
    var title: String
    var host: String
    var addedAt: Date
}

@MainActor
final class BookmarkManager: ObservableObject {
    static let shared = BookmarkManager(storageURL: defaultStorageURL)

    @Published private(set) var bookmarks: [Bookmark] = []
    @Published private(set) var storageError: String?

    private static let logger = Logger(subsystem: "app.blowtorch.browser", category: "bookmarks")
    private let persistenceURL: URL
    private let persistenceQueue = DispatchQueue(label: "app.blowtorch.bookmarks.persistence", qos: .utility)
    private var bookmarkURLs: Set<String> = []

    /// `storageURL` is injectable so persistence can be exercised in tests.
    init(storageURL: URL) {
        persistenceURL = storageURL
        do {
            let data = try Data(contentsOf: persistenceURL)
            bookmarks = try JSONDecoder().decode([Bookmark].self, from: data)
            bookmarkURLs = Set(bookmarks.map { $0.url.absoluteString })
        } catch {
            if (error as NSError).code != NSFileReadNoSuchFileError {
                storageError = "Bookmarks could not be loaded."
                Self.logger.error("Could not load bookmarks: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func contains(_ url: URL) -> Bool {
        guard let normalized = normalize(url) else { return false }
        return bookmarkURLs.contains(normalized.absoluteString)
    }

    @discardableResult
    func toggle(url: URL, title: String) -> Bool {
        guard let normalized = normalize(url) else { return false }
        if bookmarkURLs.contains(normalized.absoluteString),
           let index = bookmarks.firstIndex(where: { $0.url.absoluteString == normalized.absoluteString })
        {
            bookmarks.remove(at: index)
            bookmarkURLs.remove(normalized.absoluteString)
            persist()
            return false
        }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = normalized.host ?? ""
        bookmarks.insert(
            Bookmark(
                id: UUID(),
                url: normalized,
                title: trimmed.isEmpty ? (host.isEmpty ? "Bookmark" : host) : String(trimmed.prefix(300)),
                host: host,
                addedAt: Date()
            ),
            at: 0
        )
        bookmarkURLs.insert(normalized.absoluteString)
        persist()
        return true
    }

    func add(url: URL, title: String) {
        guard let normalized = normalize(url),
              !bookmarkURLs.contains(normalized.absoluteString)
        else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = normalized.host ?? ""
        bookmarks.insert(
            Bookmark(
                id: UUID(),
                url: normalized,
                title: trimmed.isEmpty ? (host.isEmpty ? "Bookmark" : host) : String(trimmed.prefix(300)),
                host: host,
                addedAt: Date()
            ),
            at: 0
        )
        bookmarkURLs.insert(normalized.absoluteString)
        persist()
    }

    func remove(_ bookmark: Bookmark) {
        guard let index = bookmarks.firstIndex(where: { $0.id == bookmark.id }) else { return }
        bookmarks.remove(at: index)
        bookmarkURLs.remove(bookmark.url.absoluteString)
        persist()
    }

    func remove(url: URL) {
        guard let normalized = normalize(url) else { return }
        guard bookmarkURLs.remove(normalized.absoluteString) != nil else { return }
        bookmarks.removeAll { $0.url.absoluteString == normalized.absoluteString }
        persist()
    }

    func flush() {
        persistenceQueue.sync {}
    }

    private func normalize(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let scheme = components.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              !host.isEmpty
        else { return nil }
        components.scheme = scheme
        components.host = host
        components.user = nil
        components.password = nil
        components.fragment = nil
        if components.path.isEmpty || components.path == "/" {
            components.path = ""
        }
        return components.url
    }

    private func persist() {
        let snapshot = bookmarks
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
                logger.error("Could not save bookmarks: \(error.localizedDescription, privacy: .public)")
                DispatchQueue.main.async {
                    self?.storageError = "Bookmarks could not be saved."
                }
            }
        }
    }

    private static var applicationSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Blowtorch", isDirectory: true)
    }

    private static var defaultStorageURL: URL {
        applicationSupportDirectory
            .appendingPathComponent("Browser", isDirectory: true)
            .appendingPathComponent("bookmarks.json")
    }
}
