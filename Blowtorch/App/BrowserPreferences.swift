import Combine
import Foundation
import SwiftUI

enum SearchEngine: String, CaseIterable, Identifiable {
    case google
    case bing
    case duckduckgo
    case startpage

    var id: String { rawValue }

    var title: String {
        switch self {
        case .google: return "Google"
        case .bing: return "Bing"
        case .duckduckgo: return "DuckDuckGo"
        case .startpage: return "Startpage"
        }
    }

    var subtitle: String {
        switch self {
        case .google: return "Web search"
        case .bing: return "Microsoft Search"
        case .duckduckgo: return "Instant answers"
        case .startpage: return "Google results"
        }
    }

    var template: String {
        switch self {
        case .duckduckgo: return "https://duckduckgo.com/?q={}"
        case .google: return "https://www.google.com/search?q={}"
        case .bing: return "https://www.bing.com/search?q={}"
        case .startpage: return "https://www.startpage.com/sp/search?query={}"
        }
    }
}

/// Lightweight prefs. Switches stay in UserDefaults.
@MainActor
final class BrowserPreferences: ObservableObject {
    static let shared = BrowserPreferences()

    private enum Keys {
        static let searchEngine = "blowtorch.searchEngine"
        static let useVerticalTabs = "blowtorch.useVerticalTabs"
        static let lazyLoadBackgroundTabs = "blowtorch.lazyLoadBackgroundTabs"
        /// One-time flip. Older builds stored the unload switch as on.
        static let keepBackgroundTabs = "blowtorch.keepBackgroundTabs"
        static let blockAds = "blowtorch.blockAds"
        static let allowVideoAutoplay = "blowtorch.allowVideoAutoplay"
        static let preheatNetwork = "blowtorch.preheatNetwork"
    }

    @Published var searchEngine: SearchEngine {
        didSet { UserDefaults.standard.set(searchEngine.rawValue, forKey: Keys.searchEngine) }
    }

    @Published var useVerticalTabs: Bool {
        didSet { UserDefaults.standard.set(useVerticalTabs, forKey: Keys.useVerticalTabs) }
    }

    /// Release WKWebViews for tabs that stay in the background. Default off,
    /// so switching tabs does not reload the page.
    @Published var lazyLoadBackgroundTabs: Bool {
        didSet {
            guard lazyLoadBackgroundTabs != oldValue else { return }
            UserDefaults.standard.set(lazyLoadBackgroundTabs, forKey: Keys.lazyLoadBackgroundTabs)
        }
    }

    /// When off, video waits for a gesture. Default off.
    @Published var allowVideoAutoplay: Bool {
        didSet {
            guard allowVideoAutoplay != oldValue else { return }
            UserDefaults.standard.set(allowVideoAutoplay, forKey: Keys.allowVideoAutoplay)
        }
    }

    /// Resolve the host being typed or hovered before the user commits, so the
    /// navigation skips the DNS wait. Names only; no page is fetched. Default on.
    @Published var preheatNetwork: Bool {
        didSet {
            guard preheatNetwork != oldValue else { return }
            UserDefaults.standard.set(preheatNetwork, forKey: Keys.preheatNetwork)
        }
    }

    /// Native `WKContentRuleList` ad blocking. Default on. Fewer ad requests, no page script.
    @Published var blockAds: Bool {
        didSet {
            guard blockAds != oldValue else { return }
            UserDefaults.standard.set(blockAds, forKey: Keys.blockAds)
            ContentRuleStore.shared.noteBlockingChanged()
        }
    }

    private init() {
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: Keys.searchEngine),
           let engine = SearchEngine(rawValue: raw)
        {
            searchEngine = engine
        } else {
            searchEngine = .google
            defaults.set(SearchEngine.google.rawValue, forKey: Keys.searchEngine)
        }
        useVerticalTabs = defaults.bool(forKey: Keys.useVerticalTabs)
        // Keep background pages resident. The previous default discarded them.
        if defaults.object(forKey: Keys.keepBackgroundTabs) == nil {
            defaults.set(false, forKey: Keys.lazyLoadBackgroundTabs)
            defaults.set(true, forKey: Keys.keepBackgroundTabs)
        }
        if defaults.object(forKey: Keys.lazyLoadBackgroundTabs) == nil {
            lazyLoadBackgroundTabs = false
            defaults.set(false, forKey: Keys.lazyLoadBackgroundTabs)
        } else {
            lazyLoadBackgroundTabs = defaults.bool(forKey: Keys.lazyLoadBackgroundTabs)
        }
        if defaults.object(forKey: Keys.blockAds) == nil {
            blockAds = true
        } else {
            blockAds = defaults.bool(forKey: Keys.blockAds)
        }
        if defaults.object(forKey: Keys.allowVideoAutoplay) == nil {
            allowVideoAutoplay = false
        } else {
            allowVideoAutoplay = defaults.bool(forKey: Keys.allowVideoAutoplay)
        }
        if defaults.object(forKey: Keys.preheatNetwork) == nil {
            preheatNetwork = true
            defaults.set(true, forKey: Keys.preheatNetwork)
        } else {
            preheatNetwork = defaults.bool(forKey: Keys.preheatNetwork)
        }
        PageConfiguration.prepareProcess()
    }
}
