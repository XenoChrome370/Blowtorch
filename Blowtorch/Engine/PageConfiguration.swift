import Foundation
import WebKit

/// WebKit configuration for every browsing context.
///
/// A page that leaves the window stays loaded. An idle hidden page is suspended;
/// switching back shows that same page. WebKit owns its resource cache.
@MainActor
enum PageConfiguration {
    /// Created on the first private tab. Normal browsing never allocates it.
    private static var sharedPrivateStore: WKWebsiteDataStore?
    /// One pool so a content process WebKit already launched can be reused.
    /// A fresh pool per tab would make that process unreachable.
    /// Typed as `NSObject` so the deprecated `WKProcessPool` name stays out of this file.
    private static let browsingPool: NSObject = {
        guard let kind = NSClassFromString("WKProcessPool") as? NSObject.Type else {
            preconditionFailure("WKProcessPool is not linked")
        }
        return kind.init()
    }()
    private static var didPrepare = false

    static func makeConfiguration(privateBrowsing: Bool) -> WKWebViewConfiguration {
        prepareProcess()
        let config = WKWebViewConfiguration()
        // Deprecated, and still the object WebKit counts this view's processes on.
        config.setValue(browsingPool, forKey: "processPool")
        config.websiteDataStore = privateBrowsing ? privateStore() : .default()
        applyScheduling(config)
        applyBrowserIdentity(config)
        config.allowsAirPlayForMediaPlayback = true
        config.upgradeKnownHostsToHTTPS = true
        return config
    }

    /// Popups arrive with WebKit's own configuration. Keep its process and data
    /// store; install the same scheduling policy as every other page.
    static func applyScheduling(_ config: WKWebViewConfiguration) {
        config.suppressesIncrementalRendering = false
        config.preferences.isElementFullscreenEnabled = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        // Baseline until TabManager decides. A hidden idle page is suspended.
        // Visible pages, playback, and in-flight loads stay on throttle or none.
        config.preferences.inactiveSchedulingPolicy = .throttle
        config.mediaTypesRequiringUserActionForPlayback = mediaTypesRequiringUserAction
        config.defaultWebpagePreferences.allowsContentJavaScript = true
    }

    /// WKWebView's user agent stops at `Gecko)`. Safari continues with
    /// `Version/<release> Safari/<webkit>`, and Bilibili answers the shorter
    /// string with its "browser too old" page. The suffix goes through
    /// `applicationNameForUserAgent`, so WebKit still writes its own prefix
    /// and the token ends at `Safari/`, which is the shape that page allows.
    static func applyBrowserIdentity(_ config: WKWebViewConfiguration) {
        config.applicationNameForUserAgent = browserProductToken
    }

    /// Keep video click-to-play as the default; user-started playback continues
    /// when its tab is in the background.
    static var mediaTypesRequiringUserAction: WKAudiovisualMediaTypes {
        BrowserPreferences.shared.allowVideoAutoplay ? [] : .video
    }

    static func tune(_ webView: WKWebView) {
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        // An opaque backdrop. A transparent web view keeps a second framebuffer
        // behind the page so the compositor can blend it. That surface is never shown.
        webView.underPageBackgroundColor = .windowBackgroundColor
        webView.wantsLayer = true
        webView.layer?.isOpaque = true
    }

    /// Drop legacy storage-policy keys. The content process starts with the first page.
    static func prepareProcess() {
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
        if let sharedPrivateStore { return sharedPrivateStore }
        let created = WKWebsiteDataStore.nonPersistent()
        sharedPrivateStore = created
        return created
    }

}
