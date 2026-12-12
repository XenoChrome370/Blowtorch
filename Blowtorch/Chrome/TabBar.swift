import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum TabBarPlacement {
    /// One row: back/forward, tabs, and the address field inside the active tab.
    case top
    case sidebar
}

struct TabBar: View {
    @ObservedObject var tabs: TabManager
    @ObservedObject var omnibox: OmniboxPresenter
    var placement: TabBarPlacement
    var palette: ChromePalette
    var rulesReady: Bool = true
    var rulesHelp: String = "Compiling content rules…"
    var leadingInset: CGFloat = 8
    /// Distance from the top of the window to the traffic-light center.
    var buttonCenter: CGFloat = 16

    @State private var hoveredTabID: UUID?
    @State private var draggingTabID: UUID?
    @Namespace private var tabSelection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow

    /// Tab open/close and tab selection share one motion. Reduce Motion keeps the jump.
    private var stripMotion: Animation? {
        reduceMotion ? nil : TabManager.tabStripAnimation
    }

    var body: some View {
        switch placement {
        case .top:
            topBar
        case .sidebar:
            sidebar
        }
    }

    // MARK: - Compact top bar

    private var controlPad: CGFloat {
        let center = min(34, max(12, buttonCenter))
        return max(4, center - 16)
    }

    /// Fixed height. An unconstrained bar is flexible in a VStack and splits the window with the page.
    private var barHeight: CGFloat { controlPad + 32 + 6 }

    private var topBar: some View {
        HStack(spacing: 2) {
            WindowDragArea()
                .frame(width: max(leadingInset, 4))

            navCluster

            tabCluster
                .frame(maxWidth: .infinity)
                .frame(height: 32)

            if !rulesReady {
                ProgressView()
                    .controlSize(.small)
                    .tint(palette.secondaryLabel)
                    .help(rulesHelp)
                    .padding(.horizontal, 4)
            }

            ToolbarTrailingActions(
                tabs: tabs,
                palette: palette
            )
            .padding(.trailing, 6)
        }
        .padding(.top, controlPad)
        .padding(.bottom, 6)
        .frame(height: barHeight)
        .background(palette.bar)
        .overlay(alignment: .bottom) {
            ChromeHairline(progress: tabs, color: palette.separator)
        }
    }

    private var navCluster: some View {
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

    /// One address field for the life of the bar. The scroll view stays mounted so
    /// crossing the scroll threshold doesn't rebuild it. Its width is computed from
    /// the cluster, not measured back from the row — that feedback loop collapsed
    /// the strip to zero.
    private var tabCluster: some View {
        GeometryReader { geo in
            let plus: CGFloat = 28
            let available = max(0, geo.size.width - plus)
            let layout = TabStripLayout(
                available: available,
                inactiveCount: inactiveCount,
                hasActive: tabs.activeTab != nil
            )
            HStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        strip(layout)
                    }
                    .defaultScrollAnchor(.leading)
                    .scrollDisabled(!layout.scrolls)
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(width: layout.scrolls ? nil : min(layout.contentWidth, available))
                    .frame(maxWidth: layout.scrolls ? .infinity : min(layout.contentWidth, available))
                    .onChange(of: tabs.activeTabID) { _, id in
                        guard layout.scrolls, let id else { return }
                        if reduceMotion {
                            proxy.scrollTo(id, anchor: .center)
                        } else {
                            withAnimation(TabManager.tabStripAnimation) {
                                proxy.scrollTo(id, anchor: .center)
                            }
                        }
                    }
                }

                newTabButton

                // Empty stretch after the tabs. Double-click opens a tab; drag moves the window.
                WindowDragArea(onDoubleClick: layout.scrolls ? nil : { tabs.newTab() })
                    .frame(width: layout.scrolls ? 8 : nil)
                    .frame(maxWidth: layout.scrolls ? 8 : .infinity)
            }
        }
    }

    private var inactiveCount: Int {
        guard tabs.activeTab != nil else { return tabs.tabs.count }
        return max(0, tabs.tabs.count - 1)
    }

    /// Chips stay in tab order, and the address field is a separate slot drawn on top.
    /// Selecting a tab slides that slot; the chip it leaves fades into the row.
    private func strip(_ layout: TabStripLayout) -> some View {
        let activeIndex = tabs.tabs.firstIndex(where: { $0.id == tabs.activeTabID })
        return TabStripStack(
            activeIndex: activeIndex,
            inactiveWidth: layout.inactiveWidth,
            activeWidth: layout.activeWidth
        ) {
            ForEach(tabs.tabs) { tab in
                let active = tab.id == tabs.activeTabID
                tabControl(tab, placement: .top)
                    .frame(width: layout.inactiveWidth, height: 32)
                    .opacity(active ? 0 : 1)
                    .allowsHitTesting(!active)
                    .accessibilityHidden(active)
                    .id(tab.id)
            }
            if let active = tabs.activeTab {
                ActiveTabSlot(
                    tabs: tabs,
                    omnibox: omnibox,
                    tab: active,
                    palette: palette,
                    draggingTabID: $draggingTabID,
                    onOpenInNewWindow: { openTabInNewWindow(active.id) }
                )
                .zIndex(1)
            }
        }
        .animation(stripMotion, value: tabs.activeTabID)
        .animation(stripMotion, value: tabs.tabs.map(\.id))
    }

    private var newTabButton: some View {
        ChromeIconButton(
            systemName: "plus",
            help: "New Tab (⌘T)",
            foreground: palette.secondaryLabel,
            hoverFill: palette.hover
        ) {
            tabs.newTab()
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Tabs")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.secondaryLabel)
                Text(tabs.tabs.count.formatted())
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(palette.tertiaryLabel)
                if tabs.activeTab?.isPrivate == true {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.secondaryLabel)
                        .help("Private")
                }
                Spacer(minLength: 0)
                newTabButton
            }
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .padding(.top, 2)
            .padding(.bottom, 2)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(tabs.tabs) { tab in
                            tabControl(tab, placement: .sidebar)
                                .id(tab.id)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 8)
                    .animation(stripMotion, value: tabs.tabs.map(\.id))
                    .animation(stripMotion, value: tabs.activeTabID)
                }
                .onChange(of: tabs.activeTabID) { _, id in
                    guard let id else { return }
                    if reduceMotion {
                        proxy.scrollTo(id, anchor: .center)
                    } else {
                        withAnimation(TabManager.tabStripAnimation) {
                            proxy.scrollTo(id, anchor: .center)
                        }
                    }
                }
            }

            if !rulesReady {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(palette.secondaryLabel)
                    Text("Installing blocklist")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.secondaryLabel)
                        .lineLimit(1)
                }
                .help(rulesHelp)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .frame(width: 232)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(palette.bar)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(palette.separator)
                .frame(width: 1)
        }
    }

    private func tabControl(_ tab: BrowserTab, placement: TabBarPlacement) -> some View {
        ChromeTab(
            tab: tab,
            selected: tab.id == tabs.activeTabID,
            hovered: hoveredTabID == tab.id,
            placement: placement,
            palette: palette,
            selectionNamespace: tabSelection,
            onSelect: { tabs.selectTab(tab.id) },
            onClose: { tabs.closeTab(tab.id) },
            onCloseOthers: { tabs.closeOtherTabs(keeping: tab.id) },
            onCloseToRight: { tabs.closeTabsToTheRight(of: tab.id) },
            onReload: {
                tabs.selectTab(tab.id)
                tabs.reload()
            },
            onCopyURL: {
                guard let url = tab.url else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            },
            onDuplicate: {
                tabs.newTab(privateBrowsing: tab.isPrivate, url: tab.url, focusOmnibox: false)
            },
            onOpenInNewWindow: { openTabInNewWindow(tab.id) }
        )
        .opacity(draggingTabID == tab.id ? 0.4 : 1)
        .onHover { hovering in
            hoveredTabID = hovering ? tab.id : (hoveredTabID == tab.id ? nil : hoveredTabID)
        }
        .onDrag {
            draggingTabID = tab.id
            return TabDrag.provider(for: tab.id)
        }
        .onDrop(of: [TabDrag.utType], delegate: TabReorderDropDelegate(
            targetID: tab.id,
            draggingTabID: $draggingTabID,
            onMove: { source in
                tabs.moveTab(from: source, to: tab.id)
            }
        ))
    }

    private func openTabInNewWindow(_ id: UUID) {
        guard tabs.detachForNewWindow(id) else { return }
        openWindow(id: "browser")
    }
}

// MARK: - Widths

/// Decides tab widths from the space left after back/forward and the + button.
/// Shrinking happens before scrolling so a handful of tabs stay on one row.
private struct TabStripLayout {
    var scrolls: Bool
    var inactiveWidth: CGFloat
    var activeWidth: CGFloat
    /// Width of the tab row itself, not including empty space after it.
    var contentWidth: CGFloat

    init(available: CGFloat, inactiveCount: Int, hasActive: Bool) {
        let spacing: CGFloat = 2
        let pad: CGFloat = 2
        let activeMax: CGFloat = 560
        let activeMin: CGFloat = 220
        let inactiveIdeal: CGFloat = 148
        let inactiveMin: CGFloat = 88
        let count = CGFloat(inactiveCount)
        let gaps = spacing * count + pad

        func content(active: CGFloat, inactive: CGFloat) -> CGFloat {
            gaps + (hasActive ? active : 0) + count * inactive
        }

        if available < 80 {
            scrolls = false
            inactiveWidth = inactiveIdeal
            activeWidth = 320
            contentWidth = content(active: activeWidth, inactive: inactiveWidth)
            return
        }

        if !hasActive {
            let ideal = content(active: 0, inactive: inactiveIdeal)
            scrolls = inactiveCount > 0 && ideal > available
            inactiveWidth = scrolls ? inactiveMin : inactiveIdeal
            activeWidth = 0
            contentWidth = content(active: 0, inactive: inactiveWidth)
            return
        }

        if inactiveCount == 0 {
            scrolls = false
            inactiveWidth = inactiveIdeal
            activeWidth = min(activeMax, max(180, available - pad))
            contentWidth = content(active: activeWidth, inactive: 0)
            return
        }

        if content(active: activeMax, inactive: inactiveIdeal) <= available {
            scrolls = false
            inactiveWidth = inactiveIdeal
            activeWidth = activeMax
            contentWidth = content(active: activeWidth, inactive: inactiveWidth)
            return
        }

        if content(active: activeMin, inactive: inactiveMin) <= available {
            scrolls = false
            let extra = available - content(active: activeMin, inactive: inactiveMin)
            let inactiveRoom = count * (inactiveIdeal - inactiveMin)
            let inactiveGrow = min(max(0, extra), inactiveRoom)
            inactiveWidth = inactiveMin + inactiveGrow / count
            activeWidth = min(activeMax, activeMin + max(0, extra - inactiveGrow))
            contentWidth = content(active: activeWidth, inactive: inactiveWidth)
            return
        }

        scrolls = true
        inactiveWidth = inactiveMin
        activeWidth = activeMin
        contentWidth = content(active: activeWidth, inactive: inactiveWidth)
    }
}

/// Places every tab chip in order, then the wider address-field slot over the active one.
/// Positions match `TabStripLayout.contentWidth` so the row doesn't jump when it slides.
private struct TabStripStack: Layout {
    var activeIndex: Int?
    var inactiveWidth: CGFloat
    var activeWidth: CGFloat

    private let spacing: CGFloat = 2
    private let leading: CGFloat = 1

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: contentWidth(subviewCount: subviews.count), height: 32)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let hasSlot = activeIndex != nil && !subviews.isEmpty
        let chipCount = hasSlot ? subviews.count - 1 : subviews.count
        for index in subviews.indices where !hasSlot || index < chipCount {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + origin(of: index), y: bounds.minY),
                proposal: ProposedViewSize(width: inactiveWidth, height: bounds.height)
            )
        }
        if hasSlot, let activeIndex, activeIndex < chipCount {
            subviews[chipCount].place(
                at: CGPoint(x: bounds.minX + origin(of: activeIndex), y: bounds.minY),
                proposal: ProposedViewSize(width: activeWidth, height: bounds.height)
            )
        }
    }

    private func contentWidth(subviewCount: Int) -> CGFloat {
        let chips = activeIndex == nil ? subviewCount : max(0, subviewCount - 1)
        let tabsWidth = CGFloat(chips) * inactiveWidth + CGFloat(chips) * spacing
        let active = activeIndex == nil ? 0 : activeWidth
        return leading * 2 + active + tabsWidth
    }

    private func origin(of index: Int) -> CGFloat {
        let pitch = inactiveWidth + spacing
        let expansion = activeWidth - inactiveWidth
        let extra = (activeIndex != nil && index > activeIndex!) ? expansion : 0
        return leading + CGFloat(index) * pitch + extra
    }
}

// MARK: - Active tab is the address field

private struct ActiveTabSlot: View {
    @ObservedObject var tabs: TabManager
    @ObservedObject var omnibox: OmniboxPresenter
    let tab: BrowserTab
    let palette: ChromePalette
    @Binding var draggingTabID: UUID?
    var onOpenInNewWindow: () -> Void
    @State private var hoveringSlot = false
    @State private var hoveringMark = false
    @State private var hoveringClose = false

    var body: some View {
        HStack(spacing: 4) {
            leadingMark
            LocationBar(
                tabs: tabs,
                presenter: omnibox,
                style: .embedded,
                palette: palette
            )
        }
        .padding(.leading, showsLeadingMark ? 6 : 8)
        .padding(.trailing, 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            shape
                .fill(omnibox.isFocused ? palette.fieldFocused : palette.field)
                .overlay(
                    shape.strokeBorder(
                        omnibox.isFocused ? Color.accentColor.opacity(0.9) : palette.fieldStroke,
                        lineWidth: omnibox.isFocused ? 1.5 : 1
                    )
                )
                .shadow(color: Color.black.opacity(palette.isPrivate ? 0.28 : 0.10), radius: 5, y: 2)
                .background(OmniboxFrameReporter())
        }
        .opacity(draggingTabID == tab.id ? 0.4 : 1)
        .onHover { hoveringSlot = $0 }
        .onDrop(of: [TabDrag.utType], delegate: TabReorderDropDelegate(
            targetID: tab.id,
            draggingTabID: $draggingTabID,
            onMove: { source in
                tabs.moveTab(from: source, to: tab.id)
            }
        ))
        .help(tab.statusHelp)
        .overlay {
            CommandClickCatcher(action: onOpenInNewWindow, middleAction: { tabs.closeTab(tab.id) })
                .allowsHitTesting(false)
        }
    }

    /// A loaded tab keeps its site icon. Close only covers that icon while the
    /// pointer is on it, so moving across the address field doesn't turn the
    /// favicon into an X. A blank tab has no icon, so hovering the field is enough.
    private var showsCloseOnMark: Bool {
        let blank = tab.page == .web && tab.url == nil
        if blank { return hoveringSlot || hoveringMark || hoveringClose }
        return hoveringMark || hoveringClose
    }

    private var showsLeadingMark: Bool {
        showsCloseOnMark || tab.page != .web || tab.url != nil
    }

    @ViewBuilder
    private var leadingMark: some View {
        if showsLeadingMark {
            ZStack {
                TabGlyph(tab: tab, palette: palette)
                    .opacity(showsCloseOnMark ? 0 : (tab.isSuspended ? 0.5 : 1))
                    .onDrag {
                        draggingTabID = tab.id
                        return TabDrag.provider(for: tab.id)
                    }
                if showsCloseOnMark {
                    Button {
                        tabs.closeTab(tab.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(palette.secondaryLabel)
                            .frame(width: 16, height: 16)
                            .background(Circle().fill(hoveringClose ? palette.hover : Color.clear))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hoveringClose = $0 }
                    .help("Close Tab")
                }
            }
            .frame(width: 16, height: 16)
            .onHover { hoveringMark = $0 }
        }
    }
}

// MARK: - Trailing toolbar

struct ToolbarTrailingActions: View {
    @ObservedObject var tabs: TabManager
    var palette: ChromePalette

    var body: some View {
        HStack(spacing: 1) {
            ChromeIconButton(
                systemName: "rectangle.split.2x1",
                help: "Toggle Split View (⌘⇧S)",
                emphasized: tabs.isSplitViewEnabled,
                foreground: palette.secondaryLabel,
                hoverFill: palette.hover
            ) {
                tabs.toggleSplitView()
            }
            ChromeIconButton(
                systemName: tabs.useVerticalTabs ? "rectangle.topthird.inset.filled" : "sidebar.left",
                help: tabs.useVerticalTabs ? "Hide Sidebar (⌘⇧B)" : "Show Sidebar (⌘⇧B)",
                foreground: palette.secondaryLabel,
                hoverFill: palette.hover
            ) {
                tabs.useVerticalTabs.toggle()
            }
            ChromeOverflowMenu(tabs: tabs, palette: palette)
                .frame(width: 28, height: 28)
        }
    }
}

struct ChromeOverflowMenu: NSViewRepresentable {
    @ObservedObject var tabs: TabManager
    var palette: ChromePalette

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton()
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        button.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "More")?
            .withSymbolConfiguration(config)
        button.contentTintColor = tint
        button.target = context.coordinator
        button.action = #selector(Coordinator.openMenu(_:))
        button.toolTip = "More"
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.tabs = tabs
        button.contentTintColor = tint
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(tabs: tabs)
    }

    private var tint: NSColor {
        if palette.isPrivate {
            return NSColor.white.withAlphaComponent(0.62)
        }
        return .secondaryLabelColor
    }

    @MainActor
    final class Coordinator: NSObject {
        var tabs: TabManager
        private var actions: [Int: () -> Void] = [:]

        init(tabs: TabManager) {
            self.tabs = tabs
        }

        @objc func openMenu(_ sender: NSButton) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            actions.removeAll()
            func add(
                _ title: String,
                key: String = "",
                modifiers: NSEvent.ModifierFlags = .command,
                enabled: Bool = true,
                _ action: @escaping () -> Void
            ) {
                let item = NSMenuItem(title: title, action: #selector(run(_:)), keyEquivalent: key)
                if !key.isEmpty {
                    item.keyEquivalentModifierMask = modifiers
                }
                item.target = self
                item.tag = actions.count
                item.isEnabled = enabled
                actions[item.tag] = action
                menu.addItem(item)
            }
            add("New Tab", key: "t") { [weak self] in self?.tabs.newTab() }
            add("New Private Tab", key: "n", modifiers: [.command, .shift]) { [weak self] in
                self?.tabs.newTab(privateBrowsing: true)
            }
            add("Home") { [weak self] in self?.tabs.goHome() }
            menu.addItem(.separator())
            add("Find…", key: "f") { [weak self] in
                guard let self else { return }
                NotificationCenter.default.post(name: .blowtorchToggleFindBar, object: self.tabs)
            }
            add("History", key: "y") { [weak self] in
                guard let self else { return }
                NotificationCenter.default.post(name: .blowtorchShowHistory, object: self.tabs)
            }
            add("Bookmarks") { [weak self] in
                guard let self else { return }
                NotificationCenter.default.post(name: .blowtorchShowBookmarks, object: self.tabs)
            }
            add("Downloads", key: "j") { [weak self] in
                guard let self else { return }
                NotificationCenter.default.post(name: .blowtorchShowDownloads, object: self.tabs)
            }
            add("Zoom In", key: "+") { [weak self] in self?.tabs.adjustZoom(0.1) }
            add("Zoom Out", key: "-") { [weak self] in self?.tabs.adjustZoom(-0.1) }
            add("Actual Size", key: "0") { [weak self] in self?.tabs.resetZoom() }
            menu.addItem(.separator())
            add(tabs.isSplitViewEnabled ? "Exit Split View" : "Split View", key: "s", modifiers: [.command, .shift]) { [weak self] in
                self?.tabs.toggleSplitView()
            }
            add(tabs.useVerticalTabs ? "Hide Sidebar" : "Show Sidebar", key: "b", modifiers: [.command, .shift]) { [weak self] in
                self?.tabs.useVerticalTabs.toggle()
            }
            menu.addItem(.separator())
            add("Copy Current URL", key: "c", modifiers: [.command, .shift], enabled: tabs.activeTab?.url != nil) { [weak self] in
                self?.tabs.copyActiveURL()
            }
            add("Settings…", key: ",") {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
        }

        @objc private func run(_ sender: NSMenuItem) {
            actions[sender.tag]?()
        }
    }
}

// MARK: - Theme

struct ChromePalette {
    var isPrivate: Bool
    var bar: Color
    var field: Color
    var fieldFocused: Color
    var fieldStroke: Color
    var label: Color
    var secondaryLabel: Color
    var tertiaryLabel: Color
    var separator: Color
    var hover: Color
    var highlight: Color
    var panel: Color

    static let standard = ChromePalette.resolve(isPrivate: false)

    /// Paper in light mode, warm ink in dark mode. The new-tab page sits a step
    /// darker so the toolbar reads as its own layer.
    static let windowBackground: NSColor = NSColor(name: nil, dynamicProvider: { appearance in
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return dark
            ? NSColor(srgbRed: 0.137, green: 0.133, blue: 0.125, alpha: 1)
            : NSColor(srgbRed: 0.953, green: 0.941, blue: 0.910, alpha: 1)
    })

    static func resolve(isPrivate: Bool) -> ChromePalette {
        if isPrivate {
            return ChromePalette(
                isPrivate: true,
                bar: Color(red: 0.109, green: 0.109, blue: 0.118),
                field: Color.white.opacity(0.08),
                fieldFocused: Color.white.opacity(0.14),
                fieldStroke: Color.white.opacity(0.10),
                label: Color.white.opacity(0.94),
                secondaryLabel: Color.white.opacity(0.62),
                tertiaryLabel: Color.white.opacity(0.38),
                separator: Color.white.opacity(0.10),
                hover: Color.white.opacity(0.08),
                highlight: Color.white.opacity(0.12),
                panel: Color(red: 0.17, green: 0.17, blue: 0.18)
            )
        }
        return ChromePalette(
            isPrivate: false,
            bar: Color(nsColor: windowBackground),
            field: adaptive(light: (1, 1, 1, 1), dark: (0.180, 0.173, 0.161, 1)),
            fieldFocused: adaptive(light: (1, 1, 1, 1), dark: (0.216, 0.208, 0.196, 1)),
            fieldStroke: adaptive(light: (0, 0, 0, 0.16), dark: (1, 1, 1, 0.16)),
            label: adaptive(light: (0.110, 0.098, 0.086, 1), dark: (0.957, 0.945, 0.918, 1)),
            secondaryLabel: adaptive(light: (0.110, 0.098, 0.086, 0.58), dark: (0.957, 0.945, 0.918, 0.62)),
            tertiaryLabel: adaptive(light: (0.110, 0.098, 0.086, 0.38), dark: (0.957, 0.945, 0.918, 0.38)),
            separator: adaptive(light: (0, 0, 0, 0.14), dark: (1, 1, 1, 0.14)),
            hover: adaptive(light: (0, 0, 0, 0.05), dark: (1, 1, 1, 0.08)),
            highlight: adaptive(light: (0, 0, 0, 0.08), dark: (1, 1, 1, 0.12)),
            panel: adaptive(light: (1, 1, 1, 1), dark: (0.165, 0.157, 0.149, 1))
        )
    }

    private static func adaptive(
        light: (CGFloat, CGFloat, CGFloat, CGFloat),
        dark: (CGFloat, CGFloat, CGFloat, CGFloat)
    ) -> Color {
        Color(nsColor: NSColor(name: nil, dynamicProvider: { appearance in
            let tuple = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: tuple.0, green: tuple.1, blue: tuple.2, alpha: tuple.3)
        }))
    }

    static func monogramColor(for host: String) -> Color {
        var hash: UInt64 = 5381
        for byte in host.utf8 {
            hash = ((hash << 5) &+ hash) &+ UInt64(byte)
        }
        let hue = Double(hash % 360) / 360.0
        return Color(hue: hue, saturation: 0.48, brightness: 0.72)
    }
}

enum ChromeTheme {
    static let progress = Color.accentColor
    static let findBarBackground = Color(nsColor: .windowBackgroundColor)
    static let buttonHover = Color.primary.opacity(0.08)
}

struct ChromeHairline: View {
    @ObservedObject var progress: TabManager
    var color: Color

    var body: some View {
        ZStack(alignment: .bottom) {
            Rectangle()
                .fill(color)
                .frame(height: 1)
            NavigationProgressBar(tabs: progress)
        }
        .allowsHitTesting(false)
    }
}

struct ChromeIconButton: View {
    let systemName: String
    var help: String = ""
    var disabled: Bool = false
    var emphasized: Bool = false
    var foreground: Color? = nil
    var disabledForeground: Color? = nil
    var hoverFill: Color = ChromeTheme.buttonHover
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: emphasized ? .semibold : .regular))
                .foregroundStyle(iconStyle)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovering && !disabled ? hoverFill : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.08), value: hovering)
    }

    private var iconStyle: AnyShapeStyle {
        if disabled {
            return AnyShapeStyle(disabledForeground ?? Color.secondary.opacity(0.35))
        }
        if emphasized {
            return AnyShapeStyle(Color.accentColor)
        }
        return AnyShapeStyle(foreground ?? Color.secondary)
    }
}

struct ChromeMonogram: View {
    var host: String
    var size: CGFloat = 16

    var body: some View {
        Text(letter)
            .font(.system(size: max(8, size * 0.52), weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(ChromePalette.monogramColor(for: host))
            )
    }

    private var letter: String {
        var source = host
        if source.hasPrefix("www.") {
            source.removeFirst(4)
        }
        let character = source.first(where: { $0.isLetter || $0.isNumber }) ?? "?"
        return String(character).uppercased()
    }
}

/// Command-click on a tab. SwiftUI's tap gesture drops modified clicks, and an
/// overlay that always hit-tests would block selecting, closing, and dragging.
/// This view stays out of hit testing and swallows only the command-click.
struct CommandClickCatcher: NSViewRepresentable {
    var action: () -> Void
    /// Middle-click on a tab closes it, matching Chromium. Nil when unsupported.
    var middleAction: (() -> Void)? = nil

    static var isCommandClick: Bool {
        isCommandClick(NSEvent.modifierFlags)
    }

    static func isCommandClick(_ flags: NSEvent.ModifierFlags) -> Bool {
        let flags = flags.intersection(.deviceIndependentFlagsMask)
        return flags.contains(.command) && !flags.contains(.control) && !flags.contains(.option)
    }

    func makeNSView(context: Context) -> CommandClickView {
        let view = CommandClickView()
        view.action = action
        view.middleAction = middleAction
        return view
    }

    func updateNSView(_ view: CommandClickView, context: Context) {
        view.action = action
        view.middleAction = middleAction
    }

    final class CommandClickView: NSView {
        var action: (() -> Void)?
        var middleAction: (() -> Void)?
        private var monitor: Any?
        private var armed = false
        private var armedMiddle = false

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .leftMouseUp, .otherMouseDown, .otherMouseUp]
            ) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }

        private func removeMonitor() {
            armed = false
            armedMiddle = false
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard event.window === window else { return event }
            let local = convert(event.locationInWindow, from: nil)
            let inside = bounds.width > 1 && bounds.height > 1 && bounds.contains(local)
            if event.type == .otherMouseDown {
                guard inside, event.buttonNumber == 2, let middleAction else { return event }
                armedMiddle = true
                // Closing may remove this view. Defer so the monitor callback
                // returns before the tab, and this monitor, go away.
                DispatchQueue.main.async {
                    middleAction()
                }
                return nil
            }
            if event.type == .otherMouseUp, armedMiddle {
                armedMiddle = false
                return nil
            }
            if event.type == .leftMouseDown {
                guard inside, event.clickCount == 1, CommandClickCatcher.isCommandClick(event.modifierFlags) else {
                    return event
                }
                armed = true
                return nil
            }
            guard armed else { return event }
            armed = false
            if inside {
                // Opening the window destroys this view. Defer so the monitor
                // callback returns before the tab, and this monitor, go away.
                let fire = action
                DispatchQueue.main.async {
                    fire?()
                }
            }
            return nil
        }
    }
}

/// Transparent strip that drags the window. Double-click can open a tab.
struct WindowDragArea: NSViewRepresentable {
    var onDoubleClick: (() -> Void)?

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.onDoubleClick = onDoubleClick
        return view
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.onDoubleClick = onDoubleClick
    }

    final class DragView: NSView {
        var onDoubleClick: (() -> Void)?

        override var mouseDownCanMoveWindow: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            bounds.contains(point) ? self : nil
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount >= 2 {
                onDoubleClick?()
                return
            }
            window?.performDrag(with: event)
        }
    }
}

private enum TabDrag {
    static let utType = UTType(exportedAs: "com.blowtorch.tab")

    static func provider(for id: UUID) -> NSItemProvider {
        let provider = NSItemProvider()
        let payload = Data(id.uuidString.utf8)
        provider.registerDataRepresentation(forTypeIdentifier: utType.identifier, visibility: .all) { completion in
            completion(payload, nil)
            return nil
        }
        return provider
    }
}

private struct TabReorderDropDelegate: DropDelegate {
    let targetID: UUID
    @Binding var draggingTabID: UUID?
    let onMove: (UUID) -> Void

    func dropEntered(info: DropInfo) {
        guard let draggingTabID, draggingTabID != targetID else { return }
        onMove(draggingTabID)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingTabID = nil
        return true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func validateDrop(info: DropInfo) -> Bool {
        true
    }
}

private struct TabGlyph: View {
    let tab: BrowserTab
    var palette: ChromePalette
    @ObservedObject private var favicons = FaviconStore.shared

    var body: some View {
        if tab.page == .history {
            Image(systemName: "clock")
                .font(.system(size: 11))
                .foregroundStyle(palette.secondaryLabel)
                .frame(width: 16, height: 16)
        } else if tab.page == .downloads {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 11))
                .foregroundStyle(palette.secondaryLabel)
                .frame(width: 16, height: 16)
        } else if tab.page == .bookmarks {
            Image(systemName: "star")
                .font(.system(size: 11))
                .foregroundStyle(palette.secondaryLabel)
                .frame(width: 16, height: 16)
        } else if let image = favicons.images[tab.id] {
            Image(nsImage: image)
                .resizable()
                .interpolation(.medium)
                .frame(width: 16, height: 16)
                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        } else if tab.isPrivate && tab.url == nil {
            Image(systemName: "eye.slash")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(palette.secondaryLabel)
                .frame(width: 16, height: 16)
        } else if let host = tab.url?.host, let letter = host.first {
            Text(String(letter).uppercased())
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 16, height: 16)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(ChromePalette.monogramColor(for: host))
                )
        } else if tab.isPrivate {
            Image(systemName: "eye.slash")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(palette.secondaryLabel)
                .frame(width: 16, height: 16)
        } else {
            Image(systemName: "globe")
                .font(.system(size: 11))
                .foregroundStyle(palette.secondaryLabel)
                .frame(width: 16, height: 16)
        }
    }
}

private struct ChromeTab: View {
    let tab: BrowserTab
    let selected: Bool
    let hovered: Bool
    var placement: TabBarPlacement
    var palette: ChromePalette
    var selectionNamespace: Namespace.ID
    let onSelect: () -> Void
    let onClose: () -> Void
    let onCloseOthers: () -> Void
    let onCloseToRight: () -> Void
    let onReload: () -> Void
    let onCopyURL: () -> Void
    let onDuplicate: () -> Void
    let onOpenInNewWindow: () -> Void
    @State private var hoveringClose = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsClose: Bool {
        selected || hovered
    }

    var body: some View {
        HStack(spacing: 6) {
            ZStack {
                TabGlyph(tab: tab, palette: palette)
                    .opacity(placement == .top && showsClose ? 0 : (tab.isSuspended ? 0.5 : 1))
                if placement == .top && showsClose {
                    closeButton
                }
            }
            .frame(width: 16, height: 16)

            Text(tab.title.isEmpty ? "New Tab" : tab.title)
                .lineLimit(1)
                .font(.system(size: placement == .sidebar ? 13 : 12, weight: selected ? .medium : .regular))
                .foregroundStyle(palette.label.opacity(titleOpacity))

            Spacer(minLength: 0)

            if placement == .top {
                topTrailingMark
            }

            if placement == .sidebar && tab.isPrivate {
                privateMark
            }

            if placement == .sidebar && showsClose {
                closeButton
            } else if placement == .sidebar && tab.isLoading {
                loadingDot
            }
        }
        .padding(.horizontal, placement == .sidebar ? 8 : 8)
        .padding(.vertical, placement == .sidebar ? 6 : 0)
        .frame(
            maxWidth: placement == .sidebar ? .infinity : nil,
            minHeight: placement == .sidebar ? 28 : 32,
            alignment: .leading
        )
        .background(tabBackground)
        .contentShape(Rectangle())
        .help(tab.statusHelp)
        .onTapGesture {
            if CommandClickCatcher.isCommandClick {
                onOpenInNewWindow()
            } else {
                onSelect()
            }
        }
        .overlay {
            CommandClickCatcher(action: onOpenInNewWindow, middleAction: onClose)
                .allowsHitTesting(false)
        }
        .contextMenu {
            if tab.page == .web {
                Button("Reload", action: onReload)
                if tab.url != nil {
                    Button("Copy Link", action: onCopyURL)
                    Button("Duplicate Tab", action: onDuplicate)
                }
                Divider()
            }
            Button("Move to New Window", action: onOpenInNewWindow)
            Button("Close Tab", action: onClose)
            Button("Close Other Tabs", action: onCloseOthers)
            if placement == .top {
                Button("Close Tabs to the Right", action: onCloseToRight)
            }
        }
    }

    private var titleOpacity: Double {
        if tab.isSuspended { return selected ? 0.72 : 0.48 }
        return selected ? 1 : 0.72
    }

    @ViewBuilder
    private var topTrailingMark: some View {
        if tab.isLoading {
            loadingDot
        } else if tab.isPrivate {
            privateMark
        }
    }

    private var loadingDot: some View {
        Circle()
            .fill(Color.accentColor)
            .frame(width: 6, height: 6)
            .frame(width: 12, height: 16)
            .accessibilityHidden(true)
    }

    private var privateMark: some View {
        Image(systemName: "eye.slash")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(palette.secondaryLabel)
            .frame(width: 12, height: 16)
            .accessibilityHidden(true)
    }

    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(palette.secondaryLabel)
                .frame(width: 16, height: 16)
                .background(Circle().fill(hoveringClose ? palette.hover : Color.clear))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hoveringClose = $0 }
        .help("Close Tab")
    }

    @ViewBuilder
    private var tabBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        if selected && placement == .sidebar {
            shape
                .fill(palette.highlight)
                .modifier(SidebarSelectionMotion(namespace: selectionNamespace, slides: !reduceMotion))
        } else if hovered {
            shape.fill(palette.hover)
        } else {
            shape.fill(Color.clear)
        }
    }
}

private struct SidebarSelectionMotion: ViewModifier {
    var namespace: Namespace.ID
    var slides: Bool

    func body(content: Content) -> some View {
        if slides {
            content.matchedGeometryEffect(id: "sidebar-tab-selection", in: namespace)
        } else {
            content
        }
    }
}
