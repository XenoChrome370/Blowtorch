import SwiftUI

struct BookmarksPanel: View {
    @ObservedObject var tabs: TabManager
    @ObservedObject private var manager = BookmarkManager.shared
    var tabID: UUID

    @State private var query = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        let visible = filtered
        VStack(alignment: .leading, spacing: 0) {
            header(matchCount: visible.count)
            if visible.isEmpty {
                LibraryEmptyState(
                    systemImage: "star",
                    title: query.isEmpty ? "No bookmarks yet" : "No matches",
                    message: query.isEmpty
                        ? "Use the star beside the address to save a favorite."
                        : "Try a different title or site.",
                    actionTitle: query.isEmpty ? nil : "Clear Search",
                    action: query.isEmpty ? nil : { query = "" }
                )
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 160, maximum: 220), spacing: 12)],
                        spacing: 12
                    ) {
                        ForEach(visible) { bookmark in
                            BookmarkCard(bookmark: bookmark) {
                                open(bookmark)
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
                    .padding(.bottom, 20)
                }
                .scrollBounceBehavior(.basedOnSize)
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
    }

    private func header(matchCount: Int) -> some View {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary: String? = needle.isEmpty
            ? nil
            : (matchCount == 1 ? "1 match" : "\(matchCount.formatted()) matches")
        return LibraryHeader(
            title: "Bookmarks",
            subtitle: "Favorites saved on this Mac.",
            systemImage: "star",
            count: manager.bookmarks.isEmpty ? nil : manager.bookmarks.count.formatted(),
            error: manager.storageError,
            query: $query,
            prompt: "Search bookmarks",
            summary: summary,
            focused: $searchFocused,
            onSubmit: {
                guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let bookmark = filtered.first else { return }
                open(bookmark)
            }
        ) {
            EmptyView()
        }
    }

    private var filtered: [Bookmark] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return manager.bookmarks }
        return manager.bookmarks.filter {
            $0.title.lowercased().contains(needle)
                || $0.host.lowercased().contains(needle)
                || $0.url.absoluteString.lowercased().contains(needle)
        }
    }

    private func open(_ bookmark: Bookmark) {
        tabs.focusPane(tabID)
        tabs.newTab(url: bookmark.url, focusOmnibox: false)
    }

    private struct BookmarkCard: View {
        let bookmark: Bookmark
        let open: () -> Void
        @State private var isHovered = false

        var body: some View {
            ZStack(alignment: .topTrailing) {
                Button(action: open) {
                    VStack(alignment: .leading, spacing: 8) {
                        ChromeMonogram(host: bookmark.host, size: 28)
                        Text(bookmark.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        Text(bookmark.host)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(12)
                    .frame(height: 118)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(bookmark.url.absoluteString)

                if isHovered {
                    Button {
                        BookmarkManager.shared.remove(bookmark)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Remove bookmark")
                    .padding(8)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isHovered ? Color.primary.opacity(0.07) : Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(isHovered ? 0.14 : 0.06), lineWidth: 1)
            )
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .onHover { isHovered = $0 }
            .contextMenu {
                Button("Open in New Tab", action: open)
                Button("Copy Link") { LibraryChrome.copy(bookmark.url.absoluteString) }
                Divider()
                Button("Remove Bookmark", role: .destructive) {
                    BookmarkManager.shared.remove(bookmark)
                }
            }
        }
    }
}
