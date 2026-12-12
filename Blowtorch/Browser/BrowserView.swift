import AppKit
import SwiftUI

struct BrowserView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @StateObject private var session = WindowSessionBridge()

    var body: some View {
        let tabs = session.ensure(appState: appState)
        BrowserChrome(
            tabs: tabs,
            contentRules: appState.contentRules
        )
        .background(WindowFocusBinder(tabs: tabs))
        .onAppear { FocusedBrowser.activate(tabs) }
        .task {
            // The first window restores its own tabs inline; the rest are opened
            // after it is on screen so restoring never delays the first frame.
            TabSessionStore.shared.startRestoredWindowsIfNeeded {
                openWindow(id: "browser")
            }
        }
        .onOpenURL { url in
            FocusedBrowser.activate(tabs)
            tabs.newTab(url: url)
        }
    }
}

private struct BrowserChrome: View {
    @ObservedObject var tabs: TabManager
    @ObservedObject var contentRules: ContentRuleStore
    @StateObject private var omnibox = OmniboxPresenter()
    @State private var showFindBar = false
    @State private var chromeInsets = WindowChromeInsets()
    @State private var omniboxFrame: CGRect = .zero

    private var isPrivateChrome: Bool {
        tabs.activeTab?.isPrivate == true
    }

    private var palette: ChromePalette {
        ChromePalette.resolve(isPrivate: isPrivateChrome)
    }

    var body: some View {
        VStack(spacing: 0) {
            if tabs.useVerticalTabs {
                verticalToolbar
                    .modifier(PrivateColorScheme(enabled: isPrivateChrome))
            } else {
                TabBar(
                    tabs: tabs,
                    omnibox: omnibox,
                    placement: .top,
                    palette: palette,
                    rulesReady: contentRules.isReady,
                    rulesHelp: contentRules.lastError ?? "Compiling content rules…",
                    leadingInset: chromeInsets.leading,
                    buttonCenter: chromeInsets.buttonCenter
                )
                .modifier(PrivateColorScheme(enabled: isPrivateChrome))
            }
            HStack(spacing: 0) {
                if tabs.useVerticalTabs {
                    TabBar(
                        tabs: tabs,
                        omnibox: omnibox,
                        placement: .sidebar,
                        palette: palette,
                        rulesReady: contentRules.isReady,
                        rulesHelp: contentRules.lastError ?? "Compiling content rules…"
                    )
                    .modifier(PrivateColorScheme(enabled: isPrivateChrome))
                }
                pageColumn
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(palette.bar)
        .background(WindowChromeController(insets: $chromeInsets, title: windowTitle, isPrivate: isPrivateChrome))
        .coordinateSpace(name: "browserChrome")
        .onPreferenceChange(OmniboxFieldFrameKey.self) { frame in
            guard !sameFrame(frame, omniboxFrame) else { return }
            omniboxFrame = frame
        }
        .overlay(alignment: .topLeading) {
            suggestionOverlay
        }
        .ignoresSafeArea(edges: .top)
        .onReceive(NotificationCenter.default.publisher(for: .blowtorchToggleFindBar)) { note in
            if let manager = note.object as? TabManager, manager !== tabs { return }
            if note.object == nil, FocusedBrowser.tabs !== tabs { return }
            showFindBar.toggle()
            if !showFindBar {
                tabs.clearFindHighlight()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .blowtorchShowHistory)) { note in
            if let manager = note.object as? TabManager, manager !== tabs { return }
            if note.object == nil, FocusedBrowser.tabs !== tabs { return }
            tabs.showHistory()
        }
        .onReceive(NotificationCenter.default.publisher(for: .blowtorchShowDownloads)) { note in
            if let manager = note.object as? TabManager, manager !== tabs { return }
            if note.object == nil, FocusedBrowser.tabs !== tabs { return }
            tabs.showDownloads()
        }
        .onReceive(NotificationCenter.default.publisher(for: .blowtorchShowBookmarks)) { note in
            if let manager = note.object as? TabManager, manager !== tabs { return }
            if note.object == nil, FocusedBrowser.tabs !== tabs { return }
            tabs.showBookmarks()
        }
    }

    private var windowTitle: String {
        let raw = tabs.activeTab?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let base = (raw.isEmpty || raw == "New Tab") ? "Blowtorch" : raw
        return isPrivateChrome ? "\(base) — Private" : base
    }

    private var controlPad: CGFloat {
        let center = min(34, max(12, chromeInsets.buttonCenter))
        return max(4, center - 16)
    }

    /// Sidebar layout keeps a single address field above the page. Tabs live beside it.
    private var verticalToolbar: some View {
        HStack(spacing: 2) {
            WindowDragArea()
                .frame(width: max(chromeInsets.leading, 4))
            LocationBar(
                tabs: tabs,
                presenter: omnibox,
                style: .standalone,
                palette: palette
            )
            ToolbarTrailingActions(
                tabs: tabs,
                palette: palette
            )
            .padding(.trailing, 6)
        }
        .padding(.top, controlPad)
        .padding(.bottom, 6)
        .frame(height: controlPad + 32 + 6)
        .background(palette.bar)
        .overlay(alignment: .bottom) {
            ChromeHairline(progress: tabs, color: palette.separator)
        }
    }

    private var pageColumn: some View {
        SplitViewContainer(tabs: tabs)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                if showFindBar {
                    FindBar(tabs: tabs, isPresented: $showFindBar, palette: palette)
                        .padding(.top, 8)
                        .padding(.trailing, 8)
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .bottomLeading) {
                StatusBubble(model: tabs.status, palette: palette)
            }
            .animation(.easeOut(duration: 0.12), value: showFindBar)
    }

    @ViewBuilder
    private var suggestionOverlay: some View {
        if omnibox.isOpen, omniboxFrame.width > 40, omniboxFrame.height > 8 {
            OmniboxSuggestionPanel(presenter: omnibox, palette: palette)
                .frame(width: min(omniboxFrame.width, 560))
                .fixedSize(horizontal: false, vertical: true)
                .offset(x: omniboxFrame.minX, y: omniboxFrame.maxY + 6)
                .zIndex(8)
                .transaction { $0.animation = nil }
        }
    }

    private func sameFrame(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) < 0.5
            && abs(lhs.minY - rhs.minY) < 0.5
            && abs(lhs.width - rhs.width) < 0.5
            && abs(lhs.height - rhs.height) < 0.5
    }
}

/// Darkens only the chrome in a private tab. The page keeps the system appearance,
/// so sites are not forced into dark mode.
private struct PrivateColorScheme: ViewModifier {
    var enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.environment(\.colorScheme, .dark)
        } else {
            content
        }
    }
}

struct WindowChromeInsets: Equatable {
    var leading: CGFloat = 76
    var top: CGFloat = 0
    /// Distance from the top of the window to the center of the traffic lights.
    var buttonCenter: CGFloat = 16
}

/// Pulls the page up into the title bar, reports how far the traffic lights
/// overlap that area, and keeps the window title in sync with the active tab.
struct WindowChromeController: NSViewRepresentable {
    @Binding var insets: WindowChromeInsets
    let title: String
    var isPrivate: Bool

    func makeNSView(context: Context) -> ChromeProbe {
        ChromeProbe()
    }

    func updateNSView(_ view: ChromeProbe, context: Context) {
        view.title = title
        view.isPrivate = isPrivate
        view.onInsets = { next in
            if next != insets { insets = next }
        }
        view.pushTitle()
        view.applyBackground()
    }

    final class ChromeProbe: NSView {
        var title = ""
        var isPrivate = false
        var onInsets: ((WindowChromeInsets) -> Void)?
        private var lastInsets: WindowChromeInsets?
        private var appliedPrivate: Bool?
        private var didConfigure = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            appliedPrivate = nil
            guard let window, !didConfigure else {
                pushTitle()
                applyBackground()
                report()
                return
            }
            didConfigure = true
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.styleMask.insert(.fullSizeContentView)
            window.titleVisibility = .hidden
            applyBackground()
            pushTitle()
            report()
        }

        override func layout() {
            super.layout()
            report()
        }

        func pushTitle() {
            guard let window, window.title != title else { return }
            window.title = title
        }

        func applyBackground() {
            guard let window, appliedPrivate != isPrivate else { return }
            appliedPrivate = isPrivate
            window.backgroundColor = isPrivate
                ? NSColor(srgbRed: 0.109, green: 0.109, blue: 0.118, alpha: 1)
                : ChromePalette.windowBackground
        }

        private func report() {
            guard let window, let close = window.standardWindowButton(.closeButton) else { return }
            let fullscreen = window.styleMask.contains(.fullScreen)
            let button = close.convert(close.bounds, to: nil)
            let buttonMaxX: CGFloat
            if let zoom = window.standardWindowButton(.zoomButton) {
                buttonMaxX = zoom.convert(zoom.bounds, to: nil).maxX
            } else {
                buttonMaxX = button.maxX
            }
            let viewFrame = convert(bounds, to: nil)
            let overlaps = !fullscreen && viewFrame.maxY > button.minY + 1
            let centerFromTop = fullscreen ? 22 : max(12, viewFrame.maxY - button.midY)
            let next = WindowChromeInsets(
                leading: overlaps ? buttonMaxX - viewFrame.minX + 8 : 10,
                top: overlaps ? max(0, viewFrame.maxY - button.minY + 6) : 0,
                buttonCenter: centerFromTop
            )
            guard next != lastInsets else { return }
            lastInsets = next
            onInsets?(next)
        }
    }
}

/// Link target under the pointer. Drawn over the page so the web view isn't resized.
struct StatusBubble: View {
    @ObservedObject var model: StatusModel
    var palette: ChromePalette

    var body: some View {
        if !model.text.isEmpty {
            Text(model.text)
                .font(.system(size: 11))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(palette.label)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(palette.panel)
                        .shadow(color: Color.black.opacity(palette.isPrivate ? 0.35 : 0.12), radius: 8, y: 2)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.separator, lineWidth: 1)
                )
                .frame(maxWidth: 480, alignment: .leading)
                .padding(10)
                .allowsHitTesting(false)
        }
    }
}
