import SwiftUI
import WebKit

/// Side-by-side tiling of two WKWebView tab containers with a draggable divider.
struct SplitViewContainer: View {
    @ObservedObject var tabs: TabManager
    @State private var hoveringDivider = false
    @State private var dragStartRatio: CGFloat?

    private var well: Color {
        ChromePalette.resolve(isPrivate: tabs.activeTab?.isPrivate == true).bar
    }

    var body: some View {
        Group {
            if tabs.isSplitViewEnabled,
               let leftID = tabs.splitLeftID,
               let rightID = tabs.splitRightID,
               leftID != rightID
            {
                GeometryReader { geo in
                    let ratio = min(0.72, max(0.28, tabs.splitRatio))
                    let dividerWidth: CGFloat = 6
                    let leftWidth = max(160, (geo.size.width - dividerWidth) * ratio)

                    HStack(spacing: 0) {
                        pane(id: leftID, focused: tabs.activeTabID == leftID)
                            .frame(width: leftWidth)
                            .frame(maxHeight: .infinity)
                            .animation(nil, value: tabs.activeTabID)

                        splitDivider(totalWidth: geo.size.width)

                        pane(id: rightID, focused: tabs.activeTabID == rightID)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .animation(nil, value: tabs.activeTabID)
                    }
                    .background(well)
                }
            } else if let id = tabs.activeTabID {
                page(for: id)
                    .transaction { $0.animation = nil }
                    .animation(nil, value: tabs.activeTabID)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                well
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func pane(id: UUID, focused: Bool) -> some View {
        page(for: id, focusStripe: focused)
            .transaction { $0.animation = nil }
    }

    @ViewBuilder
    private func page(for id: UUID, focusStripe: Bool = false) -> some View {
        if tabs.tab(for: id)?.page == .history {
            HistoryPanel(tabs: tabs, tabID: id)
                .overlay(alignment: .top) { focusMark(focusStripe) }
        } else if tabs.tab(for: id)?.page == .downloads {
            DownloadsPanel(tabs: tabs, tabID: id)
                .overlay(alignment: .top) { focusMark(focusStripe) }
        } else if tabs.tab(for: id)?.page == .bookmarks {
            BookmarksPanel(tabs: tabs, tabID: id)
                .overlay(alignment: .top) { focusMark(focusStripe) }
        } else if let webView = tabs.webView(for: id) {
            // The focus mark is a 2pt view inside the page host. A SwiftUI
            // overlay is a full-size layer, and split view would put one on
            // both panes.
            WebViewHost(webView: webView, showsFocusStripe: focusStripe) {
                tabs.focusPane(id)
            }
        } else {
            well
                .overlay(alignment: .top) { focusMark(focusStripe) }
        }
    }

    @ViewBuilder
    private func focusMark(_ on: Bool) -> some View {
        if on {
            Rectangle()
                .fill(Color.accentColor)
                .frame(height: 2)
                .allowsHitTesting(false)
        }
    }

    private func splitDivider(totalWidth: CGFloat) -> some View {
        let active = hoveringDivider || dragStartRatio != nil
        return ZStack {
            Rectangle()
                .fill(well)
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(active ? Color.accentColor : Color.primary.opacity(0.28))
                .frame(width: active ? 3 : 2, height: active ? 44 : 28)
        }
        .frame(width: 6)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering in
            hoveringDivider = hovering
            if hovering {
                NSCursor.resizeLeftRight.push()
            } else {
                NSCursor.resizeLeftRight.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    if dragStartRatio == nil {
                        dragStartRatio = tabs.splitRatio
                    }
                    let base = dragStartRatio ?? tabs.splitRatio
                    let proposed = base + (value.translation.width / max(totalWidth, 1))
                    tabs.splitRatio = min(0.72, max(0.28, proposed))
                }
                .onEnded { _ in
                    dragStartRatio = nil
                }
        )
        .help("Drag to resize")
    }
}
