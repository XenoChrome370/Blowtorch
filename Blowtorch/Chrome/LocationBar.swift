import AppKit
import SwiftUI

/// Where the address field sits. Compact mode draws it inside the active tab.
/// The sidebar layout keeps back/forward beside a standalone field.
enum LocationBarStyle {
    case standalone
    case embedded
}

/// A new keystroke retires the previous history scan. `Task.detached` does not
/// inherit cancellation, so the scan checks this token itself.
private final class SuggestionScan: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0

    func begin() -> Int {
        lock.lock()
        generation += 1
        let value = generation
        lock.unlock()
        return value
    }

    func isCurrent(_ generation: Int) -> Bool {
        lock.lock()
        let current = self.generation == generation
        lock.unlock()
        return current
    }
}

/// Suggestion state lives outside the field so the list can float over the page
/// instead of resizing the web view on every keystroke.
@MainActor
final class OmniboxPresenter: ObservableObject {
    @Published var suggestions: [HistoryMatch] = []
    @Published var highlight: Int?
    @Published var query: String = ""
    @Published var showsSearch = false
    @Published var isFocused = false
    @Published var pendingChoice: HistoryMatch?
    @Published var submitRequested = false

    var isOpen: Bool { showsSearch || !suggestions.isEmpty }

    func resetList() {
        if !suggestions.isEmpty { suggestions = [] }
        if highlight != nil { highlight = nil }
        if !query.isEmpty { query = "" }
        if showsSearch { showsSearch = false }
    }
}

/// Presenter writes from `onChange`, `onAppear`, and hover run after the view update.
/// Publishing during that update is undefined.
private func publishAfterUpdate(_ change: @escaping () -> Void) {
    DispatchQueue.main.async(execute: change)
}

struct OmniboxFieldFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 1, next.height > 1 {
            value = next
        }
    }
}

struct LocationBar: View {
    @ObservedObject var tabs: TabManager
    @ObservedObject var presenter: OmniboxPresenter
    @ObservedObject private var bookmarks = BookmarkManager.shared
    var style: LocationBarStyle = .standalone
    var palette: ChromePalette = .standard
    @FocusState private var focused: Bool
    @State private var draft: String = ""
    @State private var hoveringOmnibox = false
    @State private var suggestions: [HistoryMatch] = []
    @State private var suggestionTask: Task<Void, Never>?
    @State private var suggestionScan = SuggestionScan()
    /// The tab is created before this field exists, so the launch-time focus
    /// notification is missed. Claim it once the new-tab page has settled.
    @State private var pendingNewTabFocus = true

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            if style == .standalone {
                navButtons
            }
            omnibox
                .frame(maxWidth: .infinity)
        }
        .onAppear {
            let isFocused = focused
            publishAfterUpdate {
                if presenter.isFocused != isFocused {
                    presenter.isFocused = isFocused
                }
            }
        }
    }

    private var navButtons: some View {
        HStack(spacing: 0) {
            ChromeIconButton(
                systemName: "chevron.left",
                help: "Back (⌘[)",
                disabled: !(tabs.activeTab?.canGoBack ?? false),
                foreground: palette.secondaryLabel,
                disabledForeground: palette.tertiaryLabel,
                hoverFill: palette.hover
            ) {
                tabs.goBack()
            }

            ChromeIconButton(
                systemName: "chevron.right",
                help: "Forward (⌘])",
                disabled: !(tabs.activeTab?.canGoForward ?? false),
                foreground: palette.secondaryLabel,
                disabledForeground: palette.tertiaryLabel,
                hoverFill: palette.hover
            ) {
                tabs.goForward()
            }
        }
    }

    private var omnibox: some View {
        HStack(spacing: 6) {
            if let glyph = fieldGlyph {
                glyphView(glyph)
            }

            ZStack(alignment: .leading) {
                if !focused, tabs.activeTab?.url != nil, !draft.isEmpty {
                    idleURLLabel
                        .allowsHitTesting(false)
                }
                if draft.isEmpty {
                    Text(placeholder)
                        .font(.system(size: 13))
                        .foregroundStyle(palette.tertiaryLabel)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                }

                TextField("", text: $draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($focused)
                    .focusEffectDisabled()
                    .foregroundStyle(fieldTextColor)
                    .onSubmit(commit)
                    .onKeyPress(keys: [.downArrow, .upArrow]) { press in
                        moveHighlight(press.key == .downArrow ? 1 : -1)
                    }
            }

            if let id = tabs.activeTabID, let zoom = tabs.zoomFactors[id], abs(zoom - 1) > 0.01 {
                Button {
                    tabs.resetZoom()
                } label: {
                    Text("\(Int((zoom * 100).rounded()))%")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.secondaryLabel)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(palette.hover))
                }
                .buttonStyle(.plain)
                .help("Actual size (⌘0)")
            }

            if focused && !draft.isEmpty {
                FieldIconButton(
                    systemName: "xmark.circle.fill",
                    help: "Clear",
                    foreground: palette.tertiaryLabel,
                    hoverFill: palette.hover
                ) {
                    draft = ""
                }
            } else if hoveringOmnibox || focused, tabs.activeTab?.url != nil {
                FieldIconButton(
                    systemName: "doc.on.doc",
                    help: "Copy URL (⌘⇧C)",
                    foreground: palette.tertiaryLabel,
                    hoverFill: palette.hover
                ) {
                    tabs.copyActiveURL()
                }
            }

            if tabs.activeTab?.page == .web, let url = tabs.activeTab?.url {
                bookmarkButton(for: url)
            }

            reloadButton
        }
        .padding(.leading, style == .embedded ? 2 : 10)
        .padding(.trailing, 3)
        .frame(height: 32)
        .background(fieldChrome)
        .onHover { hoveringOmnibox = $0 }
        .onChange(of: tabs.activeTabID) { _, _ in
            syncFromActiveTab()
            refreshSuggestions()
        }
        .onChange(of: tabs.activeTab?.url) { _, _ in
            if !focused { syncFromActiveTab() }
        }
        .onChange(of: tabs.activeTab?.isPrivate) { _, _ in
            refreshSuggestions()
        }
        .onChange(of: draft) { _, _ in
            refreshSuggestions(resetHighlight: presenter.highlight != nil)
        }
        .onChange(of: focused) { _, isFocused in
            publishAfterUpdate {
                if presenter.isFocused != isFocused {
                    presenter.isFocused = isFocused
                }
            }
            if isFocused {
                draft = LocationResolver.editingString(for: tabs.activeTab?.url)
                selectAllInFieldEditor()
                refreshSuggestions()
            } else {
                // Resigning first responder happens before the suggestion click.
                // Leave the list up for one turn so the row can receive it.
                publishAfterUpdate {
                    guard !focused else { return }
                    syncFromActiveTab()
                    suggestions = []
                    presenter.resetList()
                }
            }
        }
        .onChange(of: presenter.pendingChoice) { _, match in
            guard let match else { return }
            publishAfterUpdate {
                presenter.pendingChoice = nil
                choose(match)
            }
        }
        .onChange(of: presenter.submitRequested) { _, requested in
            guard requested else { return }
            publishAfterUpdate {
                presenter.submitRequested = false
                submitDraft()
            }
        }
        .onAppear {
            syncFromActiveTab()
            claimNewTabFocusIfNeeded()
        }
        .onChange(of: tabs.activeTab?.isLoading) { _, _ in
            claimNewTabFocusIfNeeded()
        }
        .onExitCommand {
            if focused {
                focused = false
                syncFromActiveTab()
                suggestions = []
                publishAfterUpdate {
                    presenter.resetList()
                    tabs.activeWebView()?.window?.makeFirstResponder(tabs.activeWebView())
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .blowtorchFocusLocationBar)) { note in
            if let manager = note.object as? TabManager, manager !== tabs { return }
            if note.object == nil, FocusedBrowser.tabs !== tabs { return }
            focused = true
            draft = LocationResolver.editingString(for: tabs.activeTab?.url)
            selectAllInFieldEditor()
        }
    }

    private func bookmarkButton(for url: URL) -> some View {
        let isBookmarked = bookmarks.contains(url)
        return FieldIconButton(
            systemName: isBookmarked ? "star.fill" : "star",
            help: isBookmarked ? "Remove Bookmark (⌘D)" : "Add Bookmark (⌘D)",
            foreground: isBookmarked ? Color.accentColor : palette.tertiaryLabel,
            hoverFill: palette.hover
        ) {
            tabs.toggleActiveBookmark()
        }
    }

    private var reloadButton: some View {
        ChromeIconButton(
            systemName: tabs.activeTab?.isLoading == true ? "xmark" : "arrow.clockwise",
            help: tabs.activeTab?.isLoading == true ? "Stop" : "Reload (⌘R)",
            disabled: tabs.activeTab?.page != .web,
            foreground: palette.secondaryLabel,
            disabledForeground: palette.tertiaryLabel,
            hoverFill: palette.hover
        ) {
            if tabs.activeTab?.isLoading == true {
                tabs.stopLoading()
            } else {
                tabs.reload()
            }
        }
    }

    @ViewBuilder
    private var fieldChrome: some View {
        if style == .standalone {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            shape
                .fill(focused ? palette.fieldFocused : palette.field)
                .overlay(
                    shape.strokeBorder(
                        focused ? Color.accentColor.opacity(0.9) : palette.fieldStroke,
                        lineWidth: focused ? 1.5 : 1
                    )
                )
                .shadow(color: Color.black.opacity(palette.isPrivate ? 0.28 : 0.10), radius: 5, y: 2)
                .background(OmniboxFrameReporter())
        }
    }

    private var fieldTextColor: Color {
        if focused || tabs.activeTab?.url == nil {
            return palette.label
        }
        return .clear
    }

    private var idleURLLabel: some View {
        let parts = LocationResolver.displayParts(for: tabs.activeTab?.url)
        return HStack(spacing: 0) {
            Text(parts.host)
                .foregroundStyle(palette.label)
                .layoutPriority(1)
            Text(parts.path)
                .foregroundStyle(palette.secondaryLabel)
                .layoutPriority(0)
        }
        .font(.system(size: 13))
        .lineLimit(1)
        .truncationMode(.tail)
    }

    private var placeholder: String {
        "Search or enter an address"
    }

    private enum FieldGlyph {
        case search, secure, insecure, other
    }

    /// Embedded tabs already show a site icon. The lock stays in the standalone
    /// field, where there is no favicon beside the URL.
    private var fieldGlyph: FieldGlyph? {
        if tabs.activeTab?.page != .web { return nil }
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if focused && trimmed.isEmpty { return .search }
        let url = tabs.activeTab?.url
        if url == nil { return .search }
        switch url?.scheme?.lowercased() {
        case "http":
            return .insecure
        case "https":
            return style == .standalone ? .secure : nil
        default:
            return style == .standalone ? .other : nil
        }
    }

    @ViewBuilder
    private func glyphView(_ glyph: FieldGlyph) -> some View {
        switch glyph {
        case .search:
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.secondaryLabel)
        case .secure:
            Image(systemName: "lock.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.secondaryLabel)
                .help("Connection is secure")
        case .insecure:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .help("Not secure")
        case .other:
            Image(systemName: "globe")
                .font(.system(size: 12))
                .foregroundStyle(palette.secondaryLabel)
        }
    }

    private func refreshSuggestions(resetHighlight: Bool = false) {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // Warm the resolver while the user is still typing. Repeats are ignored,
        // so this costs one lookup per host, not one per keystroke.
        if focused, case .url(let destination) = LocationResolver.resolve(trimmed) {
            NavigationPreheat.shared.expect(destination)
        }
        let shouldSearch = focused
            && !trimmed.isEmpty
            && !trimmed.hasPrefix("!")
            && tabs.activeTab?.isPrivate != true
        let showSearch = focused && !trimmed.isEmpty && !trimmed.hasPrefix("!")
        let generation = suggestionScan.begin()
        suggestionTask?.cancel()

        guard shouldSearch else {
            updateSuggestions([], query: trimmed, showSearch: showSearch, resetHighlight: resetHighlight)
            return
        }

        let history = SessionHistory.shared.entries
        let scan = suggestionScan
        suggestionTask = Task { @MainActor in
            let next = await Task.detached(priority: .userInitiated) {
                SessionHistory.suggestions(matching: trimmed, in: history, isCancelled: {
                    !scan.isCurrent(generation)
                })
            }.value
            guard scan.isCurrent(generation) else { return }
            suggestionTask = nil
            updateSuggestions(next, query: trimmed, showSearch: showSearch, resetHighlight: resetHighlight)
        }
    }

    private func updateSuggestions(
        _ next: [HistoryMatch],
        query: String,
        showSearch: Bool,
        resetHighlight: Bool
    ) {
        if next != suggestions {
            suggestions = next
        }
        let currentHighlight = presenter.highlight
        publishAfterUpdate {
            if presenter.suggestions != next {
                presenter.suggestions = next
            }
            if presenter.query != query {
                presenter.query = query
            }
            if presenter.showsSearch != showSearch {
                presenter.showsSearch = showSearch
            }
            if resetHighlight {
                if presenter.highlight != nil {
                    presenter.highlight = nil
                }
            } else if let index = currentHighlight, index >= 0, !next.indices.contains(index), presenter.highlight == index {
                presenter.highlight = nil
            }
        }
    }

    /// Highlight slots: -1 is the search row, then each history match.
    private var highlightSlots: [Int] {
        if presenter.showsSearch {
            return [-1] + Array(suggestions.indices)
        }
        return Array(suggestions.indices)
    }

    private func moveHighlight(_ delta: Int) -> KeyPress.Result {
        let slots = highlightSlots
        guard !slots.isEmpty else { return .ignored }
        if delta > 0 {
            if let current = presenter.highlight, let index = slots.firstIndex(of: current) {
                presenter.highlight = slots[min(slots.count - 1, index + 1)]
            } else {
                presenter.highlight = slots[0]
            }
            return .handled
        }
        if let current = presenter.highlight, let index = slots.firstIndex(of: current) {
            presenter.highlight = index == 0 ? nil : slots[index - 1]
            return .handled
        }
        return .ignored
    }

    private func commit() {
        if presenter.highlight == -1 {
            submitDraft()
        } else if let index = presenter.highlight, suggestions.indices.contains(index) {
            choose(suggestions[index])
        } else {
            submitDraft()
        }
    }

    private func submitDraft() {
        let target = draft
        suggestions = []
        presenter.resetList()
        focused = false
        tabs.navigateActive(to: target)
        DispatchQueue.main.async {
            tabs.activeWebView()?.window?.makeFirstResponder(tabs.activeWebView())
        }
    }

    private func choose(_ match: HistoryMatch) {
        let target = match.url.absoluteString
        suggestions = []
        presenter.resetList()
        focused = false
        draft = LocationResolver.displayString(for: match.url)
        tabs.navigateActive(to: target)
        DispatchQueue.main.async {
            tabs.activeWebView()?.window?.makeFirstResponder(tabs.activeWebView())
        }
    }

    private func syncFromActiveTab() {
        draft = LocationResolver.displayString(for: tabs.activeTab?.url)
    }

    private func claimNewTabFocusIfNeeded() {
        guard pendingNewTabFocus else { return }
        guard tabs.activeTab?.page == .web, tabs.activeTab?.url == nil else {
            pendingNewTabFocus = false
            return
        }
        guard tabs.activeTab?.isLoading != true else { return }
        pendingNewTabFocus = false
        focused = true
        selectAllInFieldEditor()
        // WebKit takes first responder when the local start page commits.
        DispatchQueue.main.async {
            guard tabs.activeTab?.page == .web, tabs.activeTab?.url == nil else { return }
            focused = true
            selectAllInFieldEditor()
        }
    }

    private func selectAllInFieldEditor() {
        DispatchQueue.main.async {
            guard focused else { return }
            NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
        }
    }
}

/// 22pt hit target for the small glyphs inside the address field.
private struct FieldIconButton: View {
    var systemName: String
    var help: String
    var foreground: Color
    var hoverFill: Color
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(foreground)
                .frame(width: 22, height: 22)
                .background(Circle().fill(hovering ? hoverFill : Color.clear))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.08), value: hovering)
    }
}

struct OmniboxFrameReporter: View {
    var body: some View {
        GeometryReader { geo in
            Color.clear.preference(
                key: OmniboxFieldFrameKey.self,
                value: geo.frame(in: .named("browserChrome"))
            )
        }
    }
}

/// Floating address-bar results. Flat fill — a material would re-blur the page while typing.
struct OmniboxSuggestionPanel: View {
    @ObservedObject var presenter: OmniboxPresenter
    var palette: ChromePalette
    @ObservedObject private var preferences = BrowserPreferences.shared

    var body: some View {
        VStack(spacing: 1) {
            if presenter.showsSearch {
                rowButton(selected: presenter.highlight == -1) {
                    presenter.highlight = -1
                    presenter.submitRequested = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.secondaryLabel)
                            .frame(width: 16, height: 16)
                        (Text("Search \(preferences.searchEngine.title) for ")
                            + Text(presenter.query).fontWeight(.semibold))
                            .font(.system(size: 13))
                            .foregroundStyle(palette.label)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        returnMark(presenter.highlight == -1)
                    }
                }
                .onHover { inside in
                    if inside {
                        publishAfterUpdate { presenter.highlight = -1 }
                    }
                }
            }

            if presenter.showsSearch, !presenter.suggestions.isEmpty {
                Rectangle()
                    .fill(palette.separator)
                    .frame(height: 1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
            }

            ForEach(Array(presenter.suggestions.enumerated()), id: \.element.id) { index, match in
                rowButton(selected: presenter.highlight == index) {
                    presenter.pendingChoice = match
                } label: {
                    HStack(spacing: 8) {
                        ChromeMonogram(host: match.host, size: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(match.title)
                                .font(.system(size: 13))
                                .foregroundStyle(palette.label)
                                .lineLimit(1)
                            Text(match.detail)
                                .font(.system(size: 11))
                                .foregroundStyle(palette.secondaryLabel)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        returnMark(presenter.highlight == index)
                    }
                }
                .onHover { inside in
                    if inside {
                        publishAfterUpdate { presenter.highlight = index }
                    }
                }
            }
        }
        .padding(4)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.separator, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(palette.isPrivate ? 0.35 : 0.16), radius: 14, y: 6)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func rowButton<Label: View>(
        selected: Bool,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button(action: action) {
            label()
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(selected ? Color.accentColor.opacity(0.16) : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func returnMark(_ visible: Bool) -> some View {
        Image(systemName: "return")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(palette.tertiaryLabel)
            .opacity(visible ? 1 : 0)
            .accessibilityHidden(true)
    }
}

/// Thin navigation progress drawn on the toolbar hairline so it doesn't push the page down.
struct NavigationProgressBar: View {
    @ObservedObject var tabs: TabManager

    var body: some View {
        if let id = tabs.activeTabID, let state = tabs.loadState(for: id) {
            ProgressTrack(state: state)
        } else {
            Color.clear.frame(height: 2)
        }
    }
}

private struct ProgressTrack: View {
    @ObservedObject var state: TabLoadState
    @State private var visible = false

    var body: some View {
        GeometryReader { geo in
            let progress = state.model.progress
            let loading = state.model.isLoading
            ZStack(alignment: .leading) {
                Color.clear
                if visible {
                    Rectangle()
                        .fill(ChromeTheme.progress)
                        .frame(width: max(2, geo.size.width * max(progress, loading ? 0.02 : progress)))
                        .opacity(loading || progress < 1 ? 1 : 0)
                }
            }
        }
        .frame(height: 2)
        .animation(.linear(duration: 0.08), value: state.model.progress)
        .animation(.easeOut(duration: 0.2), value: visible)
        .onChange(of: state.model.isLoading) { _, loading in
            if loading {
                visible = true
            } else if state.model.progress >= 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    if !state.model.isLoading {
                        withAnimation(.easeOut(duration: 0.2)) {
                            visible = false
                        }
                    }
                }
            } else {
                visible = false
            }
        }
        .onChange(of: state.model.progress) { _, progress in
            if state.model.isLoading || (progress > 0 && progress < 1) {
                visible = true
            }
        }
        .onAppear {
            visible = state.model.isLoading || (state.model.progress > 0 && state.model.progress < 1)
        }
    }
}

extension Notification.Name {
    static let blowtorchFocusLocationBar = Notification.Name("blowtorch.focusLocationBar")
    static let blowtorchToggleFindBar = Notification.Name("blowtorch.toggleFindBar")
    static let blowtorchFindNext = Notification.Name("blowtorch.findNext")
    static let blowtorchFindPrevious = Notification.Name("blowtorch.findPrevious")
    static let blowtorchShowHistory = Notification.Name("blowtorch.showHistory")
    static let blowtorchShowDownloads = Notification.Name("blowtorch.showDownloads")
    static let blowtorchShowBookmarks = Notification.Name("blowtorch.showBookmarks")
}
