import AppKit
import SwiftUI

/// Canonical Chrome-style keyboard bindings for the shell.
enum KeyboardShortcuts {
    static let catalog: [(group: String, items: [(keys: String, action: String)])] = [
        (
            "Tabs",
            [
                ("⌘T", "New Tab"),
                ("⌘⇧N", "New Private Tab"),
                ("⌘W", "Close Tab"),
                ("⌘⇧T", "Reopen Closed Tab"),
                ("⌘⇧]", "Next Tab"),
                ("⌘⇧[", "Previous Tab"),
                ("⌃Tab", "Next Tab"),
                ("⌃⇧Tab", "Previous Tab"),
                ("⌘⌥→ / ⌘⌥←", "Next / Previous Tab"),
                ("⌘1 … ⌘8", "Jump to Tab 1–8"),
                ("⌘9", "Jump to Last Tab"),
                ("⌘-click", "Move Tab to New Window"),
                ("⌘-click link", "Open Link in New Tab"),
                ("⌘⇧-click link", "Open Link in New Tab and Switch"),
                ("Middle-click link", "Open Link in New Tab"),
                ("Middle-click tab", "Close Tab"),
            ]
        ),
        (
            "Navigation",
            [
                ("⌘L", "Focus Omnibox"),
                ("⌘K / ⌘E", "Focus Omnibox"),
                ("⌘R", "Reload"),
                ("⌘⇧R", "Hard Reload"),
                ("⌘.", "Stop Loading"),
                ("⌘[", "Back"),
                ("⌘]", "Forward"),
                ("⌘F", "Find in Page"),
                ("⌘G", "Find Next"),
                ("⌘⇧G", "Find Previous"),
                ("⌘Y", "History"),
                ("⌘J", "Downloads"),
                ("⌘D", "Add/Remove Bookmark"),
                ("⌘⌥B", "Bookmark Manager"),
                ("⌘P", "Print"),
                ("⌘⇧C", "Copy Current URL"),
            ]
        ),
        (
            "View",
            [
                ("⌘+", "Zoom In"),
                ("⌘-", "Zoom Out"),
                ("⌘0", "Actual Size"),
            ]
        ),
        (
            "Window",
            [
                ("⌘⇧W", "Close Window"),
                ("⌘⇧S", "Toggle Split View"),
                ("⌘⇧B", "Toggle Vertical Tabs"),
                ("⌘,", "Settings"),
            ]
        ),
    ]
}

struct BrowserCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Tab") {
                FocusedBrowser.tabs?.newTab()
            }
            .keyboardShortcut("t", modifiers: .command)

            Button("New Private Tab") {
                FocusedBrowser.tabs?.newTab(privateBrowsing: true)
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])

            Button("Reopen Closed Tab") {
                _ = FocusedBrowser.tabs?.reopenClosedTab()
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])

            Button("New Window") {
                openWindow(id: "browser")
            }
            .keyboardShortcut("n", modifiers: .command)
        }

        CommandMenu("Tab") {
            Button("Select Next Tab") {
                FocusedBrowser.tabs?.selectNextTab()
            }
            .keyboardShortcut("]", modifiers: [.command, .shift])

            Button("Select Previous Tab") {
                FocusedBrowser.tabs?.selectPreviousTab()
            }
            .keyboardShortcut("[", modifiers: [.command, .shift])

            Divider()

            ForEach(1...8, id: \.self) { index in
                Button("Tab \(index)") {
                    FocusedBrowser.tabs?.selectTab(atOneBasedIndex: index)
                }
                .keyboardShortcut(KeyEquivalent(Character("\(index)")), modifiers: .command)
            }

            Button("Last Tab") {
                FocusedBrowser.tabs?.selectTab(atOneBasedIndex: 9)
            }
            .keyboardShortcut("9", modifiers: .command)
        }

        // Strip File → Close / Save. ⌘W is handled in BrowserKeyMonitor so WKWebView
        // focus and SwiftUI’s buggy saveItem replacement can’t close the window.
        // History has no web view; the monitor still closes that tab.
        CommandGroup(replacing: .saveItem) {
            Button("Close Tab") {
                FocusedBrowser.tabs?.closeActiveTab()
            }

            Button("Close Window") {
                NSApp.keyWindow?.performClose(nil)
            }
            .keyboardShortcut("w", modifiers: [.command, .shift])
        }

        CommandGroup(after: .sidebar) {
            Button("Focus Location Bar") {
                if let tabs = FocusedBrowser.tabs {
                    NotificationCenter.default.post(name: .blowtorchFocusLocationBar, object: tabs)
                } else {
                    NotificationCenter.default.post(name: .blowtorchFocusLocationBar, object: nil)
                }
            }
            .keyboardShortcut("l", modifiers: .command)

            Button("Find…") {
                if let tabs = FocusedBrowser.tabs {
                    NotificationCenter.default.post(name: .blowtorchToggleFindBar, object: tabs)
                } else {
                    NotificationCenter.default.post(name: .blowtorchToggleFindBar, object: nil)
                }
            }
            .keyboardShortcut("f", modifiers: .command)

            Button("Find Next") {
                if let tabs = FocusedBrowser.tabs {
                    NotificationCenter.default.post(name: .blowtorchFindNext, object: tabs)
                } else {
                    NotificationCenter.default.post(name: .blowtorchFindNext, object: nil)
                }
            }
            .keyboardShortcut("g", modifiers: .command)

            Button("Find Previous") {
                if let tabs = FocusedBrowser.tabs {
                    NotificationCenter.default.post(name: .blowtorchFindPrevious, object: tabs)
                } else {
                    NotificationCenter.default.post(name: .blowtorchFindPrevious, object: nil)
                }
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])

            Button("Reload This Page") {
                FocusedBrowser.tabs?.reload()
            }
            .keyboardShortcut("r", modifiers: .command)

            Button("Hard Reload") {
                FocusedBrowser.tabs?.hardReload()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])

            Button("Stop Loading") {
                FocusedBrowser.tabs?.stopLoading()
            }
            .keyboardShortcut(".", modifiers: .command)

            Button("Back") {
                FocusedBrowser.tabs?.goBack()
            }
            .keyboardShortcut("[", modifiers: .command)

            Button("Forward") {
                FocusedBrowser.tabs?.goForward()
            }
            .keyboardShortcut("]", modifiers: .command)

            Button("Copy Current URL") {
                FocusedBrowser.tabs?.copyActiveURL()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])

            Button("Add/Remove Bookmark") {
                FocusedBrowser.tabs?.toggleActiveBookmark()
            }
            .keyboardShortcut("d", modifiers: .command)

            Button("Print…") {
                FocusedBrowser.tabs?.printActivePage()
            }
            .keyboardShortcut("p", modifiers: .command)

            Divider()

            Button("Zoom In") {
                FocusedBrowser.tabs?.adjustZoom(0.1)
            }
            .keyboardShortcut("=", modifiers: .command)

            Button("Zoom Out") {
                FocusedBrowser.tabs?.adjustZoom(-0.1)
            }
            .keyboardShortcut("-", modifiers: .command)

            Button("Actual Size") {
                FocusedBrowser.tabs?.resetZoom()
            }
            .keyboardShortcut("0", modifiers: .command)

            Divider()

            Button("Toggle Split View") {
                FocusedBrowser.tabs?.toggleSplitView()
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])

            Button("Toggle Vertical Tabs") {
                FocusedBrowser.tabs?.useVerticalTabs.toggle()
            }
            .keyboardShortcut("b", modifiers: [.command, .shift])
        }

        CommandMenu("Bookmarks") {
            Button("Show All Bookmarks") {
                if let tabs = FocusedBrowser.tabs {
                    NotificationCenter.default.post(name: .blowtorchShowBookmarks, object: tabs)
                } else {
                    NotificationCenter.default.post(name: .blowtorchShowBookmarks, object: nil)
                }
            }
            .keyboardShortcut("b", modifiers: [.command, .option])
        }

        CommandMenu("Downloads") {
            Button("Show All Downloads") {
                if let tabs = FocusedBrowser.tabs {
                    NotificationCenter.default.post(name: .blowtorchShowDownloads, object: tabs)
                } else {
                    NotificationCenter.default.post(name: .blowtorchShowDownloads, object: nil)
                }
            }
            .keyboardShortcut("j", modifiers: .command)
        }

        CommandMenu("History") {
            Button("Show All History") {
                if let tabs = FocusedBrowser.tabs {
                    NotificationCenter.default.post(name: .blowtorchShowHistory, object: tabs)
                } else {
                    NotificationCenter.default.post(name: .blowtorchShowHistory, object: nil)
                }
            }
            .keyboardShortcut("y", modifiers: .command)
        }
    }
}

/// Shortcuts SwiftUI Commands can’t own reliably (⌘W vs system Close, Ctrl+Tab).
@MainActor
enum BrowserKeyMonitor {
    private static var monitor: Any?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Caps Lock / Fn bits must not block ⌘W matching.
            let flags = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .subtracting([.capsLock, .numericPad, .function])
            let key = event.charactersIgnoringModifiers?.lowercased()

            // ⌘W closes the active tab in every browser window, including History
            // (no WKWebView). Settings and any other window close themselves.
            if flags == .command, key == "w" {
                guard let window = NSApp.keyWindow, !window.isSheet else { return event }
                if let tabs = FocusedBrowser.tabs(in: window) {
                    tabs.closeActiveTab()
                    return nil
                }
                guard window.styleMask.contains(.closable) else { return event }
                window.performClose(nil)
                return nil
            }

            // ⌘⇧W → close window (Chrome-style).
            if flags == [.command, .shift], key == "w" {
                NSApp.keyWindow?.performClose(nil)
                return nil
            }

            // ⌘⇧T → reopen. The menu item's enabled state is not observable, so a
            // disabled command never receives the key after a tab is closed.
            if flags == [.command, .shift], key == "t" {
                if let tabs = tabsInKeyWindow() {
                    _ = tabs.reopenClosedTab()
                    return nil
                }
                return event
            }

            // Safari-style add/remove bookmark.
            if flags == .command, key == "d" {
                if let tabs = tabsInKeyWindow() {
                    tabs.toggleActiveBookmark()
                    return nil
                }
            }

            // Chrome maps ⌘K and ⌘E to the omnibox. Menu shortcuts do not fire
            // while a page is first responder, so handle them here.
            if flags == .command, key == "k" || key == "e" {
                if let tabs = tabsInKeyWindow() {
                    NotificationCenter.default.post(name: .blowtorchFocusLocationBar, object: tabs)
                    return nil
                }
            }

            // Chrome's ⌘⇧R bypasses the cache. Also unreliable as a menu shortcut
            // when the page owns first responder.
            if flags == [.command, .shift], key == "r" {
                if let tabs = tabsInKeyWindow() {
                    tabs.hardReload()
                    return nil
                }
            }

            // Chrome's ⌘P print and ⌘⌥B bookmark manager.
            if flags == .command, key == "p" {
                if let tabs = tabsInKeyWindow() {
                    tabs.printActivePage()
                    return nil
                }
            }

            if flags == [.command, .option], key == "b" {
                if let tabs = tabsInKeyWindow() {
                    NotificationCenter.default.post(name: .blowtorchShowBookmarks, object: tabs)
                    return nil
                }
            }

            // Zoom. ⌘+ is Shift+= on a US keyboard, and the menu shortcut does not
            // fire while a page is first responder.
            if let tabs = tabsInKeyWindow() {
                if flags == .command, key == "0" {
                    tabs.resetZoom()
                    return nil
                }
                if flags == .command, key == "-" {
                    tabs.adjustZoom(-0.1)
                    return nil
                }
                if (flags == .command && (key == "=" || key == "+"))
                    || (flags == [.command, .shift] && (key == "=" || key == "+"))
                {
                    tabs.adjustZoom(0.1)
                    return nil
                }
            }

            // Ctrl+Tab / Ctrl+Shift+Tab — Chrome quick switch (exact modifiers only).
            if (flags == .control || flags == [.control, .shift]),
               event.charactersIgnoringModifiers == "\t",
               let tabs = tabsInKeyWindow()
            {
                if flags.contains(.shift) {
                    tabs.selectPreviousTab()
                } else {
                    tabs.selectNextTab()
                }
                return nil
            }

            // Chrome's ⌘⌥→ / ⌘⌥← also step between tabs (keyCode 124 / 123).
            if flags == [.command, .option], (event.keyCode == 123 || event.keyCode == 124),
               let tabs = tabsInKeyWindow()
            {
                if event.keyCode == 123 {
                    tabs.selectPreviousTab()
                } else {
                    tabs.selectNextTab()
                }
                return nil
            }

            return event
        }
    }

    /// Browser window under the keys, including when History is the visible page.
    /// Sheets keep their own keyboard handling.
    private static func tabsInKeyWindow() -> TabManager? {
        guard let window = NSApp.keyWindow, !window.isSheet else { return nil }
        return FocusedBrowser.tabs(in: window)
    }
}

typealias TabSwitchKeyMonitor = BrowserKeyMonitor
