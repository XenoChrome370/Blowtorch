import AppKit
import ObjectiveC
import SwiftUI

/// Points shell commands / key monitors at the key window's `TabManager`.
@MainActor
enum FocusedBrowser {
    private(set) static weak var tabs: TabManager?

    static func activate(_ manager: TabManager) {
        tabs = manager
    }

    static func clear(_ manager: TabManager) {
        if tabs === manager {
            tabs = nil
        }
    }

    /// Tab strip for a browser window. History has no `WKWebView`, so key
    /// routing must not depend on a page view being installed.
    static func tabs(in window: NSWindow) -> TabManager? {
        (objc_getAssociatedObject(window, &BrowserWindowMark.key) as? BrowserWindowMark)?.tabs
    }

    fileprivate static func claim(_ window: NSWindow, tabs: TabManager?, owner: NSView) {
        let mark = (objc_getAssociatedObject(window, &BrowserWindowMark.key) as? BrowserWindowMark) ?? BrowserWindowMark()
        mark.tabs = tabs
        mark.owner = owner
        objc_setAssociatedObject(window, &BrowserWindowMark.key, mark, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    fileprivate static func resign(_ window: NSWindow, owner: NSView) {
        guard let mark = objc_getAssociatedObject(window, &BrowserWindowMark.key) as? BrowserWindowMark else { return }
        guard mark.owner === owner else { return }
        objc_setAssociatedObject(window, &BrowserWindowMark.key, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
}

private final class BrowserWindowMark: NSObject {
    weak var tabs: TabManager?
    weak var owner: NSView?

    static var key: UInt8 = 0
}

/// Binds a window-local `TabManager` when its hosting window becomes key.
struct WindowFocusBinder: NSViewRepresentable {
    let tabs: TabManager

    func makeNSView(context: Context) -> FocusProbeView {
        let view = FocusProbeView()
        view.tabs = tabs
        return view
    }

    func updateNSView(_ nsView: FocusProbeView, context: Context) {
        nsView.tabs = tabs
        nsView.syncWindowMark()
    }

    final class FocusProbeView: NSView {
        weak var tabs: TabManager?
        private var becomeKeyObserver: NSObjectProtocol?
        private weak var markedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tearDownObservers()
            syncWindowMark()
            guard let window else { return }

            if window.isKeyWindow, let tabs {
                FocusedBrowser.activate(tabs)
            }

            // Keep the last browser window as the command target when Settings
            // (or another panel) becomes key. The next browser window replaces it
            // in didBecomeKey; the reference is weak, so closing the window drops it.
            becomeKeyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let tabs = self?.tabs else { return }
                    FocusedBrowser.activate(tabs)
                }
            }
        }

        deinit {
            // deinit is nonisolated, so this cannot hop through FocusedBrowser.
            if let markedWindow,
               let mark = objc_getAssociatedObject(markedWindow, &BrowserWindowMark.key) as? BrowserWindowMark,
               mark.owner === self
            {
                objc_setAssociatedObject(markedWindow, &BrowserWindowMark.key, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            }
            tearDownObservers()
        }

        func syncWindowMark() {
            if let markedWindow, markedWindow !== window {
                FocusedBrowser.resign(markedWindow, owner: self)
                self.markedWindow = nil
            }
            guard let window else { return }
            FocusedBrowser.claim(window, tabs: tabs, owner: self)
            // Lets the strip close this window when its last tab closes.
            tabs?.hostWindow = window
            markedWindow = window
        }

        private func tearDownObservers() {
            if let becomeKeyObserver {
                NotificationCenter.default.removeObserver(becomeKeyObserver)
                self.becomeKeyObserver = nil
            }
        }
    }
}
