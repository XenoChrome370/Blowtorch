import AppKit
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var prefs = BrowserPreferences.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var selectionNamespace
    @FocusState private var sidebarFocused: Bool
    @State private var selection: SettingsPane = .general
    @State private var hoveredPane: SettingsPane?

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            SettingsPager(selection: selection) { pane in
                panePage(pane)
            }
        }
        .frame(
            minWidth: 720,
            idealWidth: 800,
            maxWidth: .infinity,
            minHeight: 500,
            idealHeight: 580,
            maxHeight: .infinity
        )
        .background(Color(nsColor: .windowBackgroundColor))
        .background {
            SettingsWindowTitle(title: "Settings")
                .allowsHitTesting(false)
        }
        .onAppear { sidebarFocused = true }
    }

    private var paneAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.16) : .smooth(duration: 0.34)
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(SettingsPane.allCases) { pane in
                sidebarRow(pane)
            }
            Spacer(minLength: 16)
            Text("Version \(SettingsCopy.version)")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 10)
                .padding(.bottom, 12)
        }
        .padding(.horizontal, 10)
        .padding(.top, 14)
        .frame(width: 196)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .underPageBackgroundColor))
        .focusable()
        .focusEffectDisabled()
        .focused($sidebarFocused)
        .onKeyPress(.downArrow) {
            nudge(1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            nudge(-1)
            return .handled
        }
        .animation(paneAnimation, value: selection)
        .animation(.easeOut(duration: 0.12), value: hoveredPane)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings sections")
    }

    private func sidebarRow(_ pane: SettingsPane) -> some View {
        let selected = selection == pane
        return Button {
            select(pane)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: pane.systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(width: 18)
                Text(pane.title)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background {
                if selected {
                    SelectionPill(namespace: selectionNamespace, slides: !reduceMotion)
                } else if hoveredPane == pane {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .zIndex(selected ? 1 : 0)
        .onHover { hovering in
            hoveredPane = hovering ? pane : (hoveredPane == pane ? nil : hoveredPane)
        }
        .onKeyPress(.downArrow) {
            nudge(1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            nudge(-1)
            return .handled
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(pane.detail)
    }

    private func select(_ pane: SettingsPane) {
        guard pane != selection else { return }
        selection = pane
    }

    private func nudge(_ delta: Int) {
        let panes = Array(SettingsPane.allCases)
        guard let index = panes.firstIndex(of: selection) else { return }
        let next = index + delta
        guard panes.indices.contains(next) else { return }
        select(panes[next])
    }

    // MARK: - Pages

    private func panePage(_ pane: SettingsPane) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                paneHeader(pane)
                switch pane {
                case .general:
                    GeneralSettingsPane(prefs: prefs)
                case .performance:
                    PerformanceSettingsPane(prefs: prefs, contentRules: appState.contentRules)
                case .shortcuts:
                    ShortcutsSettingsPane()
                case .about:
                    AboutSettingsPane()
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 22)
            .padding(.bottom, 28)
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func paneHeader(_ pane: SettingsPane) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: pane.systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 36, height: 36)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                )
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(pane.title)
                    .font(.system(size: 22, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(pane.detail)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Pane model

private enum SettingsPane: String, CaseIterable, Identifiable, Hashable {
    case general, performance, shortcuts, about

    var id: String { rawValue }

    var order: Int {
        switch self {
        case .general: return 0
        case .performance: return 1
        case .shortcuts: return 2
        case .about: return 3
        }
    }

    var title: String {
        switch self {
        case .general: return "General"
        case .performance: return "Performance"
        case .shortcuts: return "Shortcuts"
        case .about: return "About"
        }
    }

    var detail: String {
        switch self {
        case .general:
            return "Search and how tabs are arranged."
        case .performance:
            return "Background tabs, ad blocking, and browsing history."
        case .shortcuts:
            return "Chrome-style bindings. They work while a page is focused."
        case .about:
            return "A fast WebKit browser for macOS."
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .performance: return "bolt"
        case .shortcuts: return "keyboard"
        case .about: return "info.circle"
        }
    }
}

private enum SettingsCopy {
    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1"
    }
}

// MARK: - Sliding pages

/// Slides the new section in from the direction of the move and fades it over the old one.
/// The first frame is placed offstage with animations disabled so the slide has a start position.
private struct SettingsPager<Content: View>: View {
    var selection: SettingsPane
    @ViewBuilder var page: (SettingsPane) -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible: SettingsPane
    @State private var outgoing: SettingsPane?
    @State private var outgoingOffset: CGFloat = 0
    @State private var incomingOffset: CGFloat = 0
    @State private var incomingOpacity: Double = 1
    @State private var interactive = true
    @State private var generation = 0

    init(selection: SettingsPane, @ViewBuilder page: @escaping (SettingsPane) -> Content) {
        self.selection = selection
        self.page = page
        _visible = State(initialValue: selection)
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let height = max(geo.size.height, 1)
            ZStack(alignment: .topLeading) {
                if let outgoing {
                    page(outgoing)
                        .id(outgoing)
                        .frame(width: width, height: height, alignment: .topLeading)
                        .offset(x: outgoingOffset)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                page(visible)
                    .id(visible)
                    .frame(width: width, height: height, alignment: .topLeading)
                    .offset(x: incomingOffset)
                    .opacity(incomingOpacity)
            }
            .frame(width: width, height: height, alignment: .topLeading)
        }
        .clipShape(Rectangle())
        .allowsHitTesting(interactive)
        .onChange(of: selection) { _, newValue in
            shift(to: newValue)
        }
    }

    private func shift(to newValue: SettingsPane) {
        guard newValue != visible else { return }
        resignTyping()
        let forward = newValue.order > visible.order
        let distance: CGFloat = reduceMotion ? 0 : 44
        generation += 1
        let token = generation
        let animation: Animation = reduceMotion
            ? .easeOut(duration: 0.16)
            : .smooth(duration: 0.34)

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            outgoing = visible
            outgoingOffset = 0
            visible = newValue
            incomingOffset = forward ? distance : -distance
            incomingOpacity = 0
            interactive = false
        }

        DispatchQueue.main.async {
            guard token == generation else { return }
            withAnimation(animation, completionCriteria: .logicallyComplete) {
                outgoingOffset = forward ? -distance * 0.4 : distance * 0.4
                incomingOffset = 0
                incomingOpacity = 1
            } completion: {
                Task { @MainActor in
                    settle(token)
                }
            }
        }
        // If the completion never runs, don't leave the page unable to receive clicks.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            Task { @MainActor in
                settle(token)
            }
        }
    }

    private func settle(_ token: Int) {
        guard token == generation else { return }
        outgoing = nil
        outgoingOffset = 0
        incomingOffset = 0
        incomingOpacity = 1
        interactive = true
    }

    private func resignTyping() {
        guard let window = NSApp.keyWindow else { return }
        if window.firstResponder is NSText {
            window.makeFirstResponder(nil)
        }
    }
}

private struct SelectionPill: View {
    var namespace: Namespace.ID
    var slides: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.accentColor.opacity(0.22))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1)
            }
            .modifier(SelectionPillMotion(namespace: namespace, slides: slides))
    }
}

private struct SelectionPillMotion: ViewModifier {
    var namespace: Namespace.ID
    var slides: Bool

    func body(content: Content) -> some View {
        if slides {
            content.matchedGeometryEffect(id: "settings-selection", in: namespace)
        } else {
            content
        }
    }
}

private struct SettingsWindowTitle: NSViewRepresentable {
    var title: String

    func makeNSView(context: Context) -> TitleView {
        let view = TitleView()
        view.title = title
        return view
    }

    func updateNSView(_ nsView: TitleView, context: Context) {
        nsView.title = title
        nsView.push()
    }

    final class TitleView: NSView {
        var title = ""

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            push()
        }

        func push() {
            guard let window, window.title != title else { return }
            window.title = title
        }
    }
}

// MARK: - General

private struct GeneralSettingsPane: View {
    @ObservedObject var prefs: BrowserPreferences
    @State private var hoveredEngine: SearchEngine?

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsSection(
                title: "Search",
                footer: "Queries typed in the address bar open with this engine."
            ) {
                VStack(spacing: 0) {
                    ForEach(Array(SearchEngine.allCases.enumerated()), id: \.element.id) { index, engine in
                        engineRow(engine)
                        if index < SearchEngine.allCases.count - 1 {
                            SettingsHairline()
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                SettingsSectionTitle("Tabs")
                HStack(alignment: .top, spacing: 12) {
                    TabLayoutCard(
                        vertical: false,
                        selected: !prefs.useVerticalTabs,
                        title: "Top bar",
                        detail: "Tabs stay beside the address field."
                    ) {
                        chooseTabs(vertical: false)
                    }
                    TabLayoutCard(
                        vertical: true,
                        selected: prefs.useVerticalTabs,
                        title: "Sidebar",
                        detail: "Tabs sit in a column. The address field stays on top."
                    ) {
                        chooseTabs(vertical: true)
                    }
                }
                .animation(.smooth(duration: 0.22), value: prefs.useVerticalTabs)
                Text("⌘⇧B switches between them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 2)
            }
        }
    }

    private func chooseTabs(vertical: Bool) {
        guard prefs.useVerticalTabs != vertical else { return }
        prefs.useVerticalTabs = vertical
    }

    private func engineRow(_ engine: SearchEngine) -> some View {
        let selected = prefs.searchEngine == engine
        return Button {
            prefs.searchEngine = engine
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(engine.title)
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                    Text(engine.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.4))
                    .contentTransition(.symbolEffect(.replace))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(engineFill(selected: selected, hovered: hoveredEngine == engine))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredEngine = hovering ? engine : (hoveredEngine == engine ? nil : hoveredEngine)
        }
        .accessibilityLabel("\(engine.title), \(engine.subtitle)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .animation(.snappy(duration: 0.2), value: selected)
        .animation(.easeOut(duration: 0.12), value: hoveredEngine == engine)
    }

    private func engineFill(selected: Bool, hovered: Bool) -> Color {
        if selected { return Color.accentColor.opacity(0.1) }
        if hovered { return Color.primary.opacity(0.04) }
        return .clear
    }
}

private struct TabLayoutCard: View {
    var vertical: Bool
    var selected: Bool
    var title: String
    var detail: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                TabLayoutGlyph(vertical: vertical, active: selected)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 4)
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 15))
                            .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.4))
                            .contentTransition(.symbolEffect(.replace))
                    }
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 32, alignment: .topLeading)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.1) : Color(nsColor: .controlBackgroundColor))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        selected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08),
                        lineWidth: selected ? 1.5 : 1
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityLabel("\(title). \(detail)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct TabLayoutGlyph: View {
    var vertical: Bool
    var active: Bool

    var body: some View {
        let strong = active ? Color.accentColor : Color.primary.opacity(0.55)
        let soft = active ? Color.accentColor.opacity(0.38) : Color.primary.opacity(0.22)
        let page = active ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06)
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
            if vertical {
                VStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(soft)
                        .frame(height: 8)
                    HStack(spacing: 4) {
                        VStack(spacing: 3) {
                            tabPill(strong)
                            tabPill(soft)
                            tabPill(soft)
                            Spacer(minLength: 0)
                        }
                        .frame(width: 26)
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(page)
                    }
                }
                .padding(8)
            } else {
                VStack(spacing: 5) {
                    HStack(spacing: 3) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(strong)
                            .frame(width: 44, height: 8)
                        tabPill(soft)
                        tabPill(soft)
                    }
                    .frame(height: 8)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(page)
                }
                .padding(8)
            }
        }
        .frame(height: 76)
        .accessibilityHidden(true)
    }

    private func tabPill(_ color: Color) -> some View {
        RoundedRectangle(cornerRadius: 2, style: .continuous)
            .fill(color)
            .frame(maxWidth: .infinity)
            .frame(height: 8)
    }
}

// MARK: - Performance

private struct PerformanceSettingsPane: View {
    @ObservedObject var prefs: BrowserPreferences
    @ObservedObject var contentRules: ContentRuleStore
    @State private var confirmClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsSection(
                title: "Speed",
                footer: "Blowtorch resolves the host you are typing or hovering before you commit, so the page's connection starts without waiting on a name lookup. Only DNS is warmed: no page, image, or connection is opened early."
            ) {
                SettingsControlRow(
                    systemName: "bolt.horizontal",
                    title: "Pre-resolve hosts",
                    subtitle: "On by default. Off means no lookup happens until you press return."
                ) {
                    Toggle("Pre-resolve hosts", isOn: $prefs.preheatNetwork)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
            }

            SettingsSection(
                title: "Background tabs",
                footer: "Background pages stay loaded. An idle page is suspended while it is out of the window, and switching back shows that same page. Playing media and pages that are still loading keep running. A new tab left behind releases its process. When the Mac is critically low on memory, the oldest idle background pages are released and restore the same way as the switch below. Optional unloading releases pages you are no longer using; split-view pages stay loaded."
            ) {
                SettingsControlRow(
                    systemName: "memorychip",
                    title: "Unload background tabs",
                    subtitle: "Off by default. Turn on to release more background pages. Turning it off leaves already unloaded tabs asleep until you open them."
                ) {
                    Toggle("Unload background tabs", isOn: $prefs.lazyLoadBackgroundTabs)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
            }

            SettingsSection(
                title: "Media",
                footer: "Audio is unchanged. Turning this on does not unload tabs."
            ) {
                SettingsControlRow(
                    systemName: "play.rectangle",
                    title: "Autoplay videos",
                    subtitle: "Off by default. Video starts when you press play. A background tab that is playing keeps running."
                ) {
                    Toggle("Autoplay videos", isOn: $prefs.allowVideoAutoplay)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
            }

            SettingsSection(title: "Blocking") {
                SettingsControlRow(
                    systemName: "shield",
                    title: "Block ads",
                    subtitle: "Ad and tracker requests are dropped in WebKit’s network stack, so pages fetch less. There is no blocker script."
                ) {
                    Toggle("Block ads", isOn: $prefs.blockAds)
                        .toggleStyle(.switch)
                        .labelsHidden()
                } extra: {
                    HStack(alignment: .center, spacing: 8) {
                        blockingStatus
                        Text(statusLine)
                            .font(.caption)
                            .foregroundStyle(statusIsWarning ? Color.orange : Color.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 2)
                }
            }

            SettingsSection(title: "History") {
                SettingsControlRow(
                    systemName: "clock",
                    title: "Browsing history",
                    subtitle: "Saved on this Mac until cleared, up to 10,000 pages. Private tabs are not recorded."
                ) {
                    Button("Clear History…") {
                        confirmClear = true
                    }
                    .controlSize(.small)
                }
            }
        }
        .alert("Clear browsing history?", isPresented: $confirmClear) {
            Button("Clear History", role: .destructive) {
                SessionHistory.shared.clear()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes saved pages from this Mac. Private tabs are never recorded.")
        }
    }

    private var statusLine: String {
        if contentRules.isReady {
            return contentRules.lastError ?? "Compiled and installed in WebKit"
        }
        return contentRules.lastError ?? "Compiling…"
    }

    private var statusIsWarning: Bool {
        !contentRules.isReady && contentRules.lastError != nil
    }

    @ViewBuilder
    private var blockingStatus: some View {
        if contentRules.isReady {
            StatusBadge(title: "Ready", tint: .green)
        } else if contentRules.lastError != nil {
            StatusBadge(title: "Issue", tint: .orange)
        } else {
            ProgressView()
                .controlSize(.small)
        }
    }
}

// MARK: - Shortcuts

private struct ShortcutsSettingsPane: View {
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            filterField
            if !trimmedQuery.isEmpty {
                Text(matchSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 2)
            }
            Group {
                if filtered.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("No matches")
                            .font(.system(size: 13, weight: .semibold))
                        Text("Try a key, like ⌘T, or an action, like “Reload”.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                } else {
                    ForEach(Array(filtered.enumerated()), id: \.offset) { _, section in
                        SettingsSection(title: section.group) {
                            VStack(spacing: 0) {
                                ForEach(Array(section.items.enumerated()), id: \.offset) { index, item in
                                    HStack(alignment: .center, spacing: 12) {
                                        Text(item.action)
                                            .font(.system(size: 13))
                                        Spacer(minLength: 12)
                                        ShortcutKeys(keys: item.keys)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    if index < section.items.count - 1 {
                                        SettingsHairline()
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .animation(.snappy(duration: 0.22), value: trimmedQuery)
        }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filtered: [(group: String, items: [(keys: String, action: String)])] {
        let needle = trimmedQuery
        guard !needle.isEmpty else { return KeyboardShortcuts.catalog }
        return KeyboardShortcuts.catalog.compactMap { section in
            let items = section.items.filter {
                $0.action.localizedCaseInsensitiveContains(needle)
                    || $0.keys.localizedCaseInsensitiveContains(needle)
            }
            guard !items.isEmpty else { return nil }
            return (section.group, items)
        }
    }

    private var matchSummary: String {
        let count = filtered.reduce(0) { $0 + $1.items.count }
        return count == 1 ? "1 match" : "\(count) matches"
    }

    private var filterField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Filter shortcuts", text: $query)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear filter")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        }
    }
}

private struct ShortcutKeys: View {
    var keys: String

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(tokens.enumerated()), id: \.offset) { _, token in
                Text(token)
                    .font(.system(size: token.count > 1 ? 11 : 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary.opacity(0.88))
                    .padding(.horizontal, token.count > 1 ? 6 : 0)
                    .frame(minWidth: 22, minHeight: 22)
                    .background {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.1))
                    }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(keys)
    }

    private var tokens: [String] {
        if keys.contains("…") { return [keys] }
        var result: [String] = []
        var word = ""
        for character in keys {
            if "⌘⇧⌃⌥".contains(character) {
                if !word.isEmpty {
                    result.append(word)
                    word = ""
                }
                result.append(String(character))
            } else {
                word.append(character)
            }
        }
        if !word.isEmpty { result.append(word) }
        return result.isEmpty ? [keys] : result
    }
}

// MARK: - About

private struct AboutSettingsPane: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .center, spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 72, height: 72)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Blowtorch")
                        .font(.system(size: 26, weight: .semibold))
                    Text("Fast WebKit browser")
                        .foregroundStyle(.secondary)
                    Text("Version \(SettingsCopy.version)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            SettingsSection(title: "Browser") {
                FactRow(title: "Loading", value: "Pages stay loaded", showsDivider: true)
                FactRow(title: "Engine", value: "WKWebView", showsDivider: true)
                FactRow(title: "Ad blocking", value: "WebKit content rules", showsDivider: false)
            }
        }
    }
}

private struct FactRow: View {
    var title: String
    var value: String
    var showsDivider: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(title)
                    .font(.system(size: 13))
                Spacer(minLength: 12)
                Text(value)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            if showsDivider {
                SettingsHairline()
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Shared chrome

private struct SettingsSection<Content: View>: View {
    var title: String
    var footer: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionTitle(title)
            SettingsCard {
                content()
            }
            if let footer, !footer.isEmpty {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
        }
    }
}

private struct SettingsSectionTitle: View {
    var title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct SettingsCard<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            content()
        }
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        }
    }
}

private struct SettingsHairline: View {
    var body: some View {
        Divider()
            .padding(.leading, 14)
    }
}

private struct SettingsIcon: View {
    var systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 28, height: 28)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            }
            .accessibilityHidden(true)
    }
}

private struct SettingsControlRow<Accessory: View, Extra: View>: View {
    var systemName: String
    var title: String
    var subtitle: String
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var extra: () -> Extra

    init(
        systemName: String,
        title: String,
        subtitle: String,
        @ViewBuilder accessory: @escaping () -> Accessory,
        @ViewBuilder extra: @escaping () -> Extra
    ) {
        self.systemName = systemName
        self.title = title
        self.subtitle = subtitle
        self.accessory = accessory
        self.extra = extra
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            SettingsIcon(systemName: systemName)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .center, spacing: 12) {
                    Text(title)
                        .font(.system(size: 13))
                    Spacer(minLength: 8)
                    accessory()
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                extra()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
    }
}

extension SettingsControlRow where Extra == EmptyView {
    init(
        systemName: String,
        title: String,
        subtitle: String,
        @ViewBuilder accessory: @escaping () -> Accessory
    ) {
        self.init(systemName: systemName, title: title, subtitle: subtitle, accessory: accessory) {
            EmptyView()
        }
    }
}

private struct StatusBadge: View {
    var title: String
    var tint: Color

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(tint.opacity(0.16)))
            .foregroundStyle(tint)
    }
}
