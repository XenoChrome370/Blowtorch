import AppKit
import Foundation
import WebKit

/// WebKit configuration for every off-screen session.
///
/// There is no window a person can see, but WebKit still expects an AppKit run
/// loop and a window host. `blowtorchd` is an accessory app for exactly that
/// reason. One process pool is shared so a content process can be reused.
@MainActor
public enum PageConfiguration {
    /// One pool so a content process WebKit already launched can be reused.
    /// A fresh pool per session would make that process unreachable.
    /// Typed as `NSObject` so the deprecated `WKProcessPool` name stays out of
    /// this file.
    private static let browsingPool: NSObject = {
        guard let kind = NSClassFromString("WKProcessPool") as? NSObject.Type else {
            preconditionFailure("WKProcessPool is not linked")
        }
        return kind.init()
    }()
    private static var didPrepare = false

    public static func makeConfiguration(privateBrowsing: Bool) -> WKWebViewConfiguration {
        makeConfiguration(privateBrowsing: privateBrowsing, nozzle: nil, blue: false)
    }

    public static func makeConfiguration(
        privateBrowsing: Bool,
        nozzle: NozzleIdentity?,
        blue: Bool,
        diagnosticsHook: Bool = true
    ) -> WKWebViewConfiguration {
        prepareProcess()
        let config = WKWebViewConfiguration()
        // Deprecated, and still the object WebKit counts this view's processes on.
        config.setValue(browsingPool, forKey: "processPool")
        config.websiteDataStore = dataStore(privateBrowsing: privateBrowsing, nozzle: nozzle, blue: blue)
        applyScheduling(config)
        applyBrowserIdentity(config)
        if diagnosticsHook {
            // A small main-frame-only ring buffer for console errors and uncaught
            // exceptions. Disable with `diagnostics_hook` false to remove it.
            config.userContentController.addUserScript(WKUserScript(
                source: PageScript.diagnosticsHook,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        }
        config.allowsAirPlayForMediaPlayback = false
        config.upgradeKnownHostsToHTTPS = true
        return config
    }

    /// Each nozzle burns through its own cookie jar. `default` uses WebKit's
    /// standard store; a named nozzle uses a persistent store keyed by its
    /// identifier; `none`, private browsing, and blue flame get a fresh
    /// in-memory store so nothing survives the session.
    public static func dataStore(
        privateBrowsing: Bool,
        nozzle: NozzleIdentity?,
        blue: Bool
    ) -> WKWebsiteDataStore {
        if privateBrowsing || blue || nozzle?.name == "none" {
            return WKWebsiteDataStore.nonPersistent()
        }
        if let nozzle,
           !NozzleIdentity.syntheticNames.contains(nozzle.name),
           let identifier = UUID(uuidString: nozzle.identifier)
        {
            return WKWebsiteDataStore(forIdentifier: identifier)
        }
        // A named nozzle with an unusable identifier must not share the default
        // store. Keep it isolated and ephemeral instead.
        if let nozzle,
           !NozzleIdentity.syntheticNames.contains(nozzle.name)
        {
            return .nonPersistent()
        }
        return .default()
    }

    public static func applyScheduling(_ config: WKWebViewConfiguration) {
        config.suppressesIncrementalRendering = false
        config.preferences.isElementFullscreenEnabled = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        // An off-screen page is idle by definition. Throttle timers except while
        // it is loading; the session host raises this during navigation.
        config.preferences.inactiveSchedulingPolicy = .throttle
        config.mediaTypesRequiringUserActionForPlayback = .video
        config.defaultWebpagePreferences.allowsContentJavaScript = true
    }

    /// WKWebView's user agent stops at `Gecko)`. Safari continues with
    /// `Version/<release> Safari/<webkit>`, and some sites answer the shorter
    /// string with a "browser too old" page.
    public static func applyBrowserIdentity(_ config: WKWebViewConfiguration) {
        config.applicationNameForUserAgent = browserProductToken
    }

    public static func tune(_ webView: WKWebView) {
        // An opaque backdrop. A transparent web view keeps a second framebuffer
        // behind the page so the compositor can blend it. That surface is never shown.
        webView.underPageBackgroundColor = .windowBackgroundColor
        webView.wantsLayer = true
        webView.layer?.isOpaque = true
    }

    /// Drop legacy storage-policy keys. The content process starts with the first page.
    public static func prepareProcess() {
        guard !didPrepare else { return }
        didPrepare = true
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "WebKitStorageBlockingPolicy")
        defaults.removeObject(forKey: "BlockStoragePolicy")
        defaults.removeObject(forKey: "blowtorch.blockThirdPartyCookies")
    }

    /// Frozen compatibility token already present in `AppleWebKit/`. The Safari
    /// token uses the same value so the two stay paired.
    private static let webKitCompatibilityVersion = "605.1.15"

    /// Resolved once. A missing or unreadable Safari bundle falls back to the
    /// release that shipped with this macOS version.
    private static let browserProductToken: String = {
        let version = installedSafariMarketingVersion() ?? approximatedSafariMarketingVersion()
        return "Version/\(version) Safari/\(webKitCompatibilityVersion)"
    }()

    private static func installedSafariMarketingVersion() -> String? {
        let plist = "/Applications/Safari.app/Contents/Info.plist"
        guard let version = NSDictionary(contentsOfFile: plist)?["CFBundleShortVersionString"] as? String else {
            return nil
        }
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count), parts.allSatisfy({ part in
            !part.isEmpty && part.allSatisfy(\.isNumber)
        }) else {
            return nil
        }
        return version
    }

    /// macOS 26 and later number Safari with the OS. macOS 14 shipped Safari 17
    /// and macOS 15 shipped Safari 18.
    private static func approximatedSafariMarketingVersion() -> String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let major = os.majorVersion >= 26 ? os.majorVersion : os.majorVersion + 3
        var parts = ["\(major)", "\(os.minorVersion)"]
        if os.patchVersion > 0 {
            parts.append("\(os.patchVersion)")
        }
        return parts.joined(separator: ".")
    }

    private static func privateStore() -> WKWebsiteDataStore {
        WKWebsiteDataStore.nonPersistent()
    }
}
