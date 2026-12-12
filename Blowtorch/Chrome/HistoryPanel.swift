import SwiftUI

/// Session history drawn as its own tab. No extra WKWebView.
struct HistoryPanel: View {
    @ObservedObject var tabs: TabManager
    @ObservedObject private var history = SessionHistory.shared
    var tabID: UUID

    @State private var query = ""
    @State private var hoveredID: String?
    @State private var selectedID: String?
    @State private var keyboardToken = 0
    @State private var confirmClear = false
    @State private var sectionCache = SectionCache()
    @FocusState private var searchFocused: Bool

    var body: some View {
        let snapshot = groupedSnapshot()
        let visible = snapshot.rows
        VStack(alignment: .leading, spacing: 0) {
            header(matchCount: visible.count)
            if visible.isEmpty {
                LibraryEmptyState(
                    systemImage: "clock",
                    title: query.isEmpty ? "No history yet" : "No matches",
                    message: query.isEmpty
                        ? "Pages you visit show up here."
                        : "Try a different title or site.",
                    actionTitle: query.isEmpty ? nil : "Clear Search",
                    action: query.isEmpty ? nil : { query = "" }
                )
            } else {
                list(snapshot.sections)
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
        .alert("Clear browsing history?", isPresented: $confirmClear) {
            Button("Clear History", role: .destructive) {
                history.clear()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes saved pages from this Mac. Private tabs are never recorded.")
        }
    }

    private func header(matchCount: Int) -> some View {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary: String? = needle.isEmpty
            ? nil
            : (matchCount == 1 ? "1 match" : "\(matchCount.formatted()) matches")
        return LibraryHeader(
            title: "History",
            subtitle: "Saved on this Mac, up to 10,000 pages. Private tabs are not listed.",
            systemImage: "clock",
            count: history.entries.isEmpty ? nil : history.entries.count.formatted(),
            error: history.storageError,
            query: $query,
            prompt: "Search history",
            summary: summary,
            focused: $searchFocused,
            onSubmit: openSelection,
            onMove: moveSelection
        ) {
            Button("Clear", role: .destructive) {
                confirmClear = true
            }
            .controlSize(.small)
            .disabled(history.entries.isEmpty)
            .help("Clear browsing history")
        }
    }

    private func list(_ sections: [HistorySection]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.entries) { entry in
                                row(entry)
                            }
                        } header: {
                            sectionHeader(section.title, count: section.entries.count)
                        }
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

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(count.formatted())
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 4)
        .background(Color(nsColor: ChromePalette.windowBackground))
    }

    private func row(_ entry: HistoryEntry) -> some View {
        let hovered = hoveredID == entry.id
        let selected = selectedID == entry.id
        return ZStack(alignment: .trailing) {
            Button {
                open(entry)
            } label: {
                HStack(spacing: 10) {
                    ChromeMonogram(host: entry.host, size: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(entry.host)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Text(entry.lastVisited.formatted(date: .omitted, time: .shortened))
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                        .opacity(hovered ? 0 : 1)
                        .frame(width: 64, alignment: .trailing)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(entry.url.absoluteString)

            if hovered {
                Button {
                    history.remove(url: entry.url)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Remove from history")
                .padding(.trailing, 16)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(LibraryChrome.rowFill(selected: selected, hovered: hovered))
        )
        .padding(.horizontal, 10)
        .id(entry.id)
        .onHover { inside in
            hoveredID = inside ? entry.id : (hoveredID == entry.id ? nil : hoveredID)
            if inside { selectedID = entry.id }
        }
        .contextMenu {
            Button("Open in New Tab") { open(entry) }
            Button("Copy Link") { LibraryChrome.copy(entry.url.absoluteString) }
            Divider()
            Button("Remove from History", role: .destructive) {
                history.remove(url: entry.url)
            }
        }
    }

    private struct HistorySection: Identifiable {
        var id: String
        var title: String
        var entries: [HistoryEntry]
    }

    private func sections(from source: [HistoryEntry]) -> [HistorySection] {
        var result: [HistorySection] = []
        result.reserveCapacity(8)
        for entry in source {
            let title = dayTitle(for: entry.lastVisited)
            if let index = result.indices.last, result[index].title == title {
                result[index].entries.append(entry)
            } else {
                result.append(HistorySection(id: title, title: title, entries: [entry]))
            }
        }
        return result
    }

    private func dayTitle(for date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if calendar.component(.year, from: date) == calendar.component(.year, from: Date()) {
            return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    private final class SectionCache {
        var revision = -1
        var query = ""
        var rows: [HistoryEntry] = []
        var sections: [HistorySection] = []
    }

    private func groupedSnapshot() -> (rows: [HistoryEntry], sections: [HistorySection]) {
        let revision = history.revision
        if sectionCache.revision == revision, sectionCache.query == query {
            return (sectionCache.rows, sectionCache.sections)
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rows: [HistoryEntry]
        if needle.isEmpty {
            rows = history.entries
        } else {
            rows = history.entries.filter { entry in
                entry.title.range(of: needle, options: .caseInsensitive) != nil
                    || entry.host.range(of: needle, options: .caseInsensitive) != nil
                    || entry.urlKey.range(of: needle, options: .caseInsensitive) != nil
            }
        }
        let sections = sections(from: rows)
        sectionCache.revision = revision
        sectionCache.query = query
        sectionCache.rows = rows
        sectionCache.sections = sections
        return (rows, sections)
    }

    private func moveSelection(_ delta: Int) {
        let rows = groupedSnapshot().rows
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
        let rows = groupedSnapshot().rows
        if let selectedID, let entry = rows.first(where: { $0.id == selectedID }) {
            open(entry)
            return
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, let entry = rows.first else { return }
        open(entry)
    }

    private func open(_ entry: HistoryEntry) {
        tabs.focusPane(tabID)
        tabs.newTab(url: entry.url, focusOmnibox: false)
    }
}
