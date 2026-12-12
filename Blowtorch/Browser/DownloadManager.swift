import AppKit
import Combine
import Foundation
import os
import WebKit

enum DownloadStatus: String, Codable, Equatable {
    case inProgress
    case completed
    case failed
    case cancelled
    case interrupted
}

struct BrowserDownload: Identifiable, Codable, Equatable {
    var id: UUID
    var filename: String
    var sourceURL: String
    var destinationPath: String?
    var status: DownloadStatus
    var startedAt: Date
    var receivedBytes: Int64
    var expectedBytes: Int64
    var errorMessage: String?
    var isPrivate: Bool

    var progress: Double? {
        guard expectedBytes > 0 else { return nil }
        return min(1, Double(receivedBytes) / Double(expectedBytes))
    }

    var fileURL: URL? {
        destinationPath.map(URL.init(fileURLWithPath:))
    }
}

@MainActor
final class DownloadManager: NSObject, ObservableObject, WKDownloadDelegate {
    static let shared = DownloadManager(
        metadataURL: defaultMetadataURL,
        downloadDirectory: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    )

    @Published private(set) var downloads: [BrowserDownload] = []
    @Published private(set) var storageError: String?

    private static let logger = Logger(subsystem: "app.blowtorch.browser", category: "downloads")
    private let metadataURL: URL
    let downloadDirectory: URL

    private var activeDownloads: [UUID: WKDownload] = [:]
    private var downloadIDs: [ObjectIdentifier: UUID] = [:]
    private var progressObservations: [UUID: NSKeyValueObservation] = [:]
    private var cancelledDownloads: Set<UUID> = []
    private var reservedDestinations: Set<URL> = []
    private let persistenceQueue = DispatchQueue(label: "app.blowtorch.downloads.persistence", qos: .utility)

    /// Both locations are injectable so metadata recovery and persistence can
    /// be exercised without writing to the user's real folders.
    init(metadataURL: URL, downloadDirectory: URL) {
        self.metadataURL = metadataURL
        self.downloadDirectory = downloadDirectory
        super.init()
        do {
            let data = try Data(contentsOf: metadataURL)
            downloads = try JSONDecoder().decode([BrowserDownload].self, from: data)
            for index in downloads.indices where downloads[index].status == .inProgress {
                downloads[index].status = .interrupted
                downloads[index].errorMessage = "The app closed before this download finished."
            }
        } catch {
            if (error as NSError).code != NSFileReadNoSuchFileError {
                storageError = "Download history could not be loaded."
                Self.logger.error("Could not load downloads: \(error.localizedDescription, privacy: .public)")
            }
        }
        if downloads.contains(where: { $0.status == .interrupted }) {
            persist()
        }
    }

    func begin(_ download: WKDownload, sourceURL: URL?, isPrivate: Bool) {
        let id = UUID()
        let originalURL = sourceURL ?? download.originalRequest?.url
        let item = BrowserDownload(
            id: id,
            filename: "Preparing download…",
            sourceURL: originalURL?.absoluteString ?? "",
            destinationPath: nil,
            status: .inProgress,
            startedAt: Date(),
            receivedBytes: 0,
            expectedBytes: 0,
            errorMessage: nil,
            isPrivate: isPrivate
        )
        downloads.insert(item, at: 0)
        activeDownloads[id] = download
        downloadIDs[ObjectIdentifier(download)] = id
        download.delegate = self
        progressObservations[id] = download.progress.observe(\.fractionCompleted, options: [.initial, .new]) {
            [weak self] progress, _ in
            let received = progress.completedUnitCount
            let expected = progress.totalUnitCount
            DispatchQueue.main.async {
                self?.updateProgress(id, received: received, expected: expected)
            }
        }
        persist()
    }

    func cancel(_ id: UUID) {
        guard let download = activeDownloads[id] else { return }
        cancelledDownloads.insert(id)
        download.cancel { [weak self] _ in
            Task { @MainActor in
                self?.finish(id, status: .cancelled)
            }
        }
    }

    func removeFromList(_ id: UUID) {
        guard !activeDownloads.keys.contains(id) else { return }
        downloads.removeAll { $0.id == id }
        persist()
    }

    func clearFinished() {
        downloads.removeAll { $0.status != .inProgress }
        persist()
    }

    func flush() {
        persistenceQueue.sync {}
    }

    func openFolder() {
        do {
            try FileManager.default.createDirectory(
                at: downloadDirectory,
                withIntermediateDirectories: true
            )
            guard NSWorkspace.shared.open(downloadDirectory) else {
                throw CocoaError(.fileNoSuchFile)
            }
        } catch {
            storageError = "The downloads folder could not be opened."
            Self.logger.error("Could not open downloads folder: \(error.localizedDescription, privacy: .public)")
        }
    }

    func reveal(_ id: UUID) {
        guard let item = downloads.first(where: { $0.id == id }),
              let url = item.fileURL,
              FileManager.default.fileExists(atPath: url.path)
        else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func open(_ id: UUID) {
        guard let item = downloads.first(where: { $0.id == id }),
              let url = item.fileURL,
              FileManager.default.fileExists(atPath: url.path)
        else { return }
        NSWorkspace.shared.open(url)
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        guard let id = downloadIDs[ObjectIdentifier(download)] else {
            completionHandler(nil)
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: downloadDirectory,
                withIntermediateDirectories: true
            )
            let destination = uniqueDestination(for: suggestedFilename)
            update(id) { item in
                item.filename = destination.lastPathComponent
                item.destinationPath = destination.path
            }
            persist()
            completionHandler(destination)
        } catch {
            update(id) {
                $0.errorMessage = error.localizedDescription
            }
            finish(id, status: .failed)
            completionHandler(nil)
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let id = downloadIDs[ObjectIdentifier(download)] else { return }
        finish(id, status: .completed)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let id = downloadIDs[ObjectIdentifier(download)] else { return }
        update(id) {
            $0.errorMessage = error.localizedDescription
        }
        finish(id, status: cancelledDownloads.contains(id) ? .cancelled : .failed)
    }

    private func updateProgress(_ id: UUID, received: Int64, expected: Int64) {
        guard activeDownloads[id] != nil,
              let index = downloads.firstIndex(where: { $0.id == id })
        else { return }
        let current = downloads[index]
        let nextProgress = expected > 0 ? Double(received) / Double(expected) : 0
        let currentProgress = current.progress ?? 0
        guard (expected > 0 && received >= expected) || expected != current.expectedBytes
                || abs(nextProgress - currentProgress) >= 0.01
        else { return }
        update(id) {
            $0.receivedBytes = received
            $0.expectedBytes = expected
        }
    }

    private func finish(_ id: UUID, status: DownloadStatus) {
        update(id) { $0.status = status }
        if let download = activeDownloads.removeValue(forKey: id) {
            downloadIDs.removeValue(forKey: ObjectIdentifier(download))
        }
        progressObservations.removeValue(forKey: id)?.invalidate()
        cancelledDownloads.remove(id)
        persist()
    }

    private func update(_ id: UUID, _ change: (inout BrowserDownload) -> Void) {
        guard let index = downloads.firstIndex(where: { $0.id == id }) else { return }
        change(&downloads[index])
    }

    private func uniqueDestination(for suggestedFilename: String) -> URL {
        let leaf = URL(fileURLWithPath: suggestedFilename).lastPathComponent
        let filename = leaf.isEmpty ? "Download" : leaf
        let original = downloadDirectory.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: original.path)
                || reservedDestinations.contains(original)
        else {
            reservedDestinations.insert(original)
            return original
        }

        let ext = original.pathExtension
        let base = original.deletingPathExtension().lastPathComponent
        for suffix in 2... {
            let candidateName = ext.isEmpty ? "\(base) (\(suffix))" : "\(base) (\(suffix)).\(ext)"
            let candidate = downloadDirectory.appendingPathComponent(candidateName)
            if !FileManager.default.fileExists(atPath: candidate.path),
               !reservedDestinations.contains(candidate)
            {
                reservedDestinations.insert(candidate)
                return candidate
            }
        }
        preconditionFailure("No available download filename")
    }

    private func persist() {
        let snapshot = Self.persistedItems(downloads)
        let destination = metadataURL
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
                logger.error("Could not save downloads: \(error.localizedDescription, privacy: .public)")
                DispatchQueue.main.async {
                    self?.storageError = "Download history could not be saved."
                }
            }
        }
    }

    /// Private downloads stay in memory only.
    nonisolated static func persistedItems(_ downloads: [BrowserDownload]) -> [BrowserDownload] {
        downloads.filter { !$0.isPrivate }
    }

    private static var applicationSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Blowtorch", isDirectory: true)
    }

    private static var defaultMetadataURL: URL {
        applicationSupportDirectory
            .appendingPathComponent("Browser", isDirectory: true)
            .appendingPathComponent("downloads.json")
    }
}
