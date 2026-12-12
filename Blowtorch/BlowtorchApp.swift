import SwiftUI

@main
struct BlowtorchApp: App {
    @NSApplicationDelegateAdaptor(BlowtorchAppDelegate.self) private var appDelegate
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup(id: "browser") {
            Group {
                if AppRuntime.isRunningTests {
                    // Tests only exercise model code. Skip the browser window,
                    // which would restore a session and start WebKit.
                    Color.clear
                } else {
                    BrowserView()
                        .environmentObject(appState)
                        .task {
                            BrowserKeyMonitor.install()
                            await appState.bootstrap()
                        }
                }
            }
            .frame(minWidth: 900, minHeight: 600)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 760)
        .commands {
            BrowserCommands()
        }
        .handlesExternalEvents(matching: Set(arrayLiteral: "*"))

        Settings {
            SettingsView()
                .environmentObject(appState)
        }
        .defaultSize(width: 800, height: 580)
        .windowResizability(.contentMinSize)
        // Settings reintroduces File → Close (⌘W) unless stripped per-scene.
        .commands {
            CommandGroup(replacing: .saveItem) {}
        }
    }

    @MainActor
    final class BlowtorchAppDelegate: NSObject, NSApplicationDelegate {
        func applicationDidResignActive(_ notification: Notification) {
            flushStores()
        }

        func applicationWillTerminate(_ notification: Notification) {
            flushStores()
        }

        private func flushStores() {
            guard !AppRuntime.isRunningTests else { return }
            SessionHistory.shared.flush()
            BookmarkManager.shared.flush()
            DownloadManager.shared.flush()
            TabSessionStore.shared.flush()
        }
    }
}
