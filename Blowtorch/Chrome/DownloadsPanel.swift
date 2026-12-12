import SwiftUI

struct DownloadsPanel: View {
    @ObservedObject var tabs: TabManager
    @ObservedObject private var manager = DownloadManager.shared
    var tabID: UUID

    @State private var query = ""
    @State private var hoveredID: UUID?
    @State private var selectedID: UUID?
    @State private var keyboardToken = 0
    @State private var confirmClear = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        let visible = filtered
        VStack(alignment: .leading, spacing: 0) {
            header(matchCount: visible.count)
            if visible.isEmpty {
                LibraryEmptyState(
                    systemImage: "arrow.down.circle",
                    title: query.isEmpty ? "No downloads yet" : "No matches",
                    message: query.isEmpty
                        ? "Files you download from pages will appear here."
                        : "Try a different filename or site.",
                    actionTitle: query.isEmpty ? nil : "Clear Search",
                    action: query.isEmpty ? nil : { query = "" }
                )
            } else {
                list(visible)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: ChromePalette.windowBackground))
        .onAppear {
            guard tabs.activeTabID == tabID else { return }
            searchFocused = true
        }
        .onChange(of: searchFocused) { _, isFocused in
            if isFocused { tabs.focusPane(tabID) }
        }
        .onChange(of: query) { _, _ in
            selectedID = nil
        }
        .alert("Clear finished downloads?", isPresented: $confirmClear) {
            Button("Clear List", role: .destructive) {
                manager.clearFinished()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes finished items from this list. Files stay in your Downloads folder.")
        }
    }

    private func header(matchCount: Int) -> some View {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary: String? = needle.isEmpty
            ? nil
            : (matchCount == 1 ? "1 match" : "\(matchCount.formatted()) matches")
        let hasFinished = manager.downloads.contains { $0.status != .inProgress }
        return LibraryHeader(
            title: "Downloads",
            subtitle: "Saved in your Downloads folder.",
            systemImage: "arrow.down.circle",
            count: manager.downloads.isEmpty ? nil : manager.downloads.count.formatted(),
            error: manager.storageError,
            query: $query,
            prompt: "Search downloads",
            summary: summary,
            focused: $searchFocused,
            onSubmit: openSelection,
            onMove: moveSelection
        ) {
            Button("Show Folder") {
                manager.openFolder()
            }
            .controlSize(.small)
            .help("Open the Downloads folder")
            Button("Clear Finished", role: .destructive) {
                confirmClear = true
            }
            .controlSize(.small)
            .disabled(!hasFinished)
            .help("Remove finished items from this list. Files stay in Downloads.")
        }
    }

    private func list(_ visible: [BrowserDownload]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visible) { item in
                        row(item)
                    }
                }
                .padding(.bottom, 12)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: keyboardToken) { _, _ in
                guard let selectedID else { return }
                proxy.scrollTo(selectedID, anchor: .center)
            }
        }
    }

    private func row(_ item: BrowserDownload) -> some View {
        let hovered = hoveredID == item.id
        let selected = selectedID == item.id
        let sourceHost = URL(string: item.sourceURL)?.host ?? ""
        let tint = statusColor(item.status)
        return ZStack(alignment: .trailing) {
            Button {
                open(item)
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: icon(for: item.status))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(tint)
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(tint.opacity(0.12))
                        )
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.filename)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if item.status == .inProgress {
                            if let progress = item.progress {
                                ProgressView(value: progress)
                                    .progressViewStyle(.linear)
                                    .tint(Color.accentColor)
                            } else {
                                ProgressView()
                                    .progressViewStyle(.linear)
                                    .tint(Color.accentColor)
                            }
                            Text(progressLabel(item))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text(detail(for: item, sourceHost: sourceHost))
                                .font(.system(size: 11))
                                .foregroundStyle(item.status == .failed ? Color.red : Color.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    Text(item.startedAt.formatted(date: .omitted, time: .shortened))
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                        .opacity(hovered ? 0 : 1)
                        .frame(width: 64, alignment: .trailing)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.destinationPath ?? item.sourceURL)

            if hovered {
                rowActions(item)
                    .padding(.trailing, 16)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(LibraryChrome.rowFill(selected: selected, hovered: hovered))
        )
        .padding(.horizontal, 10)
        .id(item.id)
        .onHover { inside in
            hoveredID = inside ? item.id : (hoveredID == item.id ? nil : hoveredID)
            if inside { selectedID = item.id }
        }
        .contextMenu {
            if canOpen(item) {
                Button("Open") { open(item) }
                Button("Show in Finder") { manager.reveal(item.id) }
            }
            Button("Copy Link") { LibraryChrome.copy(item.sourceURL) }
            Divider()
            if item.status == .inProgress {
                Button("Cancel Download", role: .destructive) { manager.cancel(item.id) }
            } else {
                Button("Remove from List", role: .destructive) { manager.removeFromList(item.id) }
            }
        }
    }

    @ViewBuilder
    private func rowActions(_ item: BrowserDownload) -> some View {
        HStack(spacing: 2) {
            if item.status == .inProgress {
                Button {
                    manager.cancel(item.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Cancel download")
            } else {
                if canOpen(item) {
                    Button {
                        manager.reveal(item.id)
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Show in Finder")
                }
                Button {
                    manager.removeFromList(item.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Remove from list")
            }
        }
    }

    private var filtered: [BrowserDownload] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return manager.downloads }
        return manager.downloads.filter {
            $0.filename.lowercased().contains(needle)
                || $0.sourceURL.lowercased().contains(needle)
                || ($0.errorMessage?.lowercased().contains(needle) ?? false)
        }
    }

    private func moveSelection(_ delta: Int) {
        let rows = filtered
        guard !rows.isEmpty else { return }
        let index = selectedID.flatMap { id in rows.firstIndex { $0.id == id } }
        let next: Int
        if let index {
            next = min(max(0, index + delta), rows.count - 1)
        } else {
            next = delta > 0 ? 0 : rows.count - 1
        }
        selectedID = rows[next].id
        keyboardToken += 1
    }

    private func openSelection() {
        let rows = filtered
        if let selectedID, let item = rows.first(where: { $0.id == selectedID }) {
            open(item)
            return
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, let item = rows.first else { return }
        open(item)
    }

    private func progressLabel(_ item: BrowserDownload) -> String {
        if item.expectedBytes > 0, let fraction = item.progress {
            let percent = Int((fraction * 100).rounded())
            return "\(percent)% · \(DownloadBytes.string(item.receivedBytes)) of \(DownloadBytes.string(item.expectedBytes))"
        }
        if item.receivedBytes > 0 {
            return DownloadBytes.string(item.receivedBytes)
        }
        return "Downloading"
    }

    private func detail(for item: BrowserDownload, sourceHost: String) -> String {
        switch item.status {
        case .completed:
            guard canOpen(item) else { return "File not found" }
            return sourceHost.isEmpty ? "Downloaded" : sourceHost
        case .failed:
            return item.errorMessage ?? "Download failed"
        case .cancelled:
            return "Cancelled"
        case .interrupted:
            return "Interrupted"
        case .inProgress:
            return sourceHost
        }
    }

    private func icon(for status: DownloadStatus) -> String {
        switch status {
        case .inProgress: return "arrow.down.circle"
        case .completed: return "checkmark.circle"
        case .failed: return "exclamationmark.circle"
        case .cancelled: return "xmark.circle"
        case .interrupted: return "pause.circle"
        }
    }

    private func statusColor(_ status: DownloadStatus) -> Color {
        switch status {
        case .inProgress: return Color.accentColor
        case .completed: return Color.secondary
        case .failed: return Color.red
        case .cancelled, .interrupted: return Color.orange
        }
    }

    private func canOpen(_ item: BrowserDownload) -> Bool {
        guard item.status == .completed, let url = item.fileURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    private func open(_ item: BrowserDownload) {
        guard canOpen(item) else { return }
        manager.open(item.id)
    }
}

private enum DownloadBytes {
    static let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static func string(_ bytes: Int64) -> String {
        formatter.string(fromByteCount: bytes)
    }
}
